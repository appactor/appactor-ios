import Foundation
import StoreKit

/// Normalized StoreKit 2 subscription renewal state derived from `Product.SubscriptionInfo.status`.
enum AppActorSK2RenewalState: String, Sendable, Equatable {
    case subscribed
    case expired
    case inGracePeriod = "in_grace_period"
    case inBillingRetryPeriod = "in_billing_retry_period"
    case revoked
    case unknown

    init(storeKitState: Product.SubscriptionInfo.RenewalState) {
        switch storeKitState {
        case .subscribed:
            self = .subscribed
        case .expired:
            self = .expired
        case .inGracePeriod:
            self = .inGracePeriod
        case .inBillingRetryPeriod:
            self = .inBillingRetryPeriod
        case .revoked:
            self = .revoked
        default:
            self = .unknown
        }
    }
}

/// Extracted subscription status and renewal signal from StoreKit 2.
struct AppActorSubscriptionStatusSnapshot: Sendable, Equatable {
    let groupId: String
    let transactionId: String
    let originalTransactionId: String
    let productId: String
    let jwsRepresentation: String
    let state: AppActorSK2RenewalState
    let willAutoRenew: Bool
    let autoRenewPreference: String?
    let isRevoked: Bool

    /// Auto-renew was turned off while still in the active period.
    var isCancelled: Bool {
        !willAutoRenew && state == .subscribed
    }

    /// Subscription is currently in billing grace period.
    var isInGracePeriod: Bool {
        state == .inGracePeriod
    }

    /// Subscription is currently in billing retry.
    var isInBillingRetry: Bool {
        state == .inBillingRetryPeriod
    }

    /// A downgrade or cross-grade is scheduled for the next renewal period.
    var hasScheduledPlanChange: Bool {
        guard let autoRenewPreference, !autoRenewPreference.isEmpty else {
            return false
        }
        return autoRenewPreference != productId
    }

    /// Any lifecycle state transition that requires webhook-less backend visibility.
    var hasLifecycleAlert: Bool {
        isCancelled || isInGracePeriod || isInBillingRetry || hasScheduledPlanChange || isRevoked
    }

    /// Stable comparison fingerprint used to avoid redundant backend syncs across foreground switches.
    var fingerprint: String {
        "tx=\(transactionId)|state=\(state.rawValue)|renew=\(willAutoRenew)|pref=\(autoRenewPreference ?? "")|rev=\(isRevoked)"
    }
}

/// Abstraction for querying StoreKit 2 subscription status snapshots (testable in unit tests).
protocol AppActorStoreKitSubscriptionStatusProviding: Sendable {
    func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot]
    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot]
}

extension AppActorStoreKitSubscriptionStatusProviding {
    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken _: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(subscriptionGroupIds: subscriptionGroupIds)
    }
}

/// Live StoreKit 2 subscription status inspector covering cancellations, grace periods,
/// billing retry periods, scheduled downgrades, and revocations.
struct AppActorLiveStoreKitSubscriptionStatusProvider: AppActorStoreKitSubscriptionStatusProviding {

    func collectStatusSnapshots(subscriptionGroupIds: Set<String>) async -> [AppActorSubscriptionStatusSnapshot] {
        await collectStatusSnapshots(subscriptionGroupIds: subscriptionGroupIds, expectedAppAccountToken: nil)
    }

    func collectStatusSnapshots(
        subscriptionGroupIds: Set<String>,
        expectedAppAccountToken: UUID?
    ) async -> [AppActorSubscriptionStatusSnapshot] {
        var resolvedGroupIds = subscriptionGroupIds
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken
               ),
               let groupId = txn.subscriptionGroupID,
               !groupId.isEmpty {
                resolvedGroupIds.insert(groupId)
            }
        }
        guard !resolvedGroupIds.isEmpty else { return [] }

        var snapshots: [AppActorSubscriptionStatusSnapshot] = []
        for groupId in resolvedGroupIds.sorted() {
            guard let statuses = try? await Product.SubscriptionInfo.status(for: groupId) else {
                continue
            }
            for status in statuses {
                guard case .verified(let renewalInfo) = status.renewalInfo,
                      case .verified(let transaction) = status.transaction,
                      AppActorStoreKitSilentSyncFetcher.belongsToExpectedAccount(
                          transactionAppAccountToken: transaction.appAccountToken,
                          expectedAppAccountToken: expectedAppAccountToken
                      ) else {
                    continue
                }
                let state = AppActorSK2RenewalState(storeKitState: status.state)
                snapshots.append(
                    AppActorSubscriptionStatusSnapshot(
                        groupId: groupId,
                        transactionId: String(transaction.id),
                        originalTransactionId: String(transaction.originalID),
                        productId: transaction.productID,
                        jwsRepresentation: status.transaction.jwsRepresentation,
                        state: state,
                        willAutoRenew: renewalInfo.willAutoRenew,
                        autoRenewPreference: renewalInfo.autoRenewPreference,
                        isRevoked: state == .revoked || transaction.revocationDate != nil
                    )
                )
            }
        }
        return snapshots
    }
}

/// Coordinates webhook-less subscription status & revocation synchronization on launch and foreground return.
actor AppActorSubscriptionStatusSyncCoordinator {

    static let defaultCooldown: TimeInterval = 60
    private static let storagePrefix = "appactor_sk2_sub_status_sync_"

    private let storage: any AppActorPaymentStorage
    private let statusProvider: any AppActorStoreKitSubscriptionStatusProviding
    private let minimumSyncInterval: TimeInterval

    private var isSyncing = false
    private var lastSyncedAt: Date?

    init(
        storage: any AppActorPaymentStorage,
        statusProvider: any AppActorStoreKitSubscriptionStatusProviding = AppActorLiveStoreKitSubscriptionStatusProvider(),
        minimumSyncInterval: TimeInterval = defaultCooldown
    ) {
        self.storage = storage
        self.statusProvider = statusProvider
        self.minimumSyncInterval = minimumSyncInterval
    }

    static func fingerprintsStorageKey(appUserId: String) -> String {
        "\(storagePrefix)\(appUserId)"
    }

    static func clearFingerprints(storage: any AppActorPaymentStorage, appUserId: String) {
        storage.remove(forKey: fingerprintsStorageKey(appUserId: appUserId))
    }

    /// Computes which status snapshots represent new or changed states relative to persisted fingerprints.
    static func changedSnapshots(
        _ snapshots: [AppActorSubscriptionStatusSnapshot],
        previousFingerprints: [String: String]
    ) -> [AppActorSubscriptionStatusSnapshot] {
        snapshots.filter { snapshot in
            let prior = previousFingerprints[snapshot.originalTransactionId]
            return prior != snapshot.fingerprint && (snapshot.hasLifecycleAlert || snapshot.state == .subscribed || prior != nil)
        }
    }

    /// Syncs changed subscription statuses and un-ledgered revocations to `/v1/payment/restore/apple`
    /// with `sourceIntent = "sync"`, subject to singleflight + cooldown throttling unless `force == true`.
    func syncIfNeeded(
        appUserId: String,
        expectedAppAccountToken: UUID? = nil,
        knownGroupIds: Set<String>,
        silentSyncFetcher: any AppActorStoreKitSilentSyncFetcherProtocol,
        client: any AppActorPaymentClientProtocol,
        processor: AppActorPaymentProcessor?,
        customerManager: AppActorCustomerManager,
        force: Bool = false,
        now: Date = Date(),
        isIdentityCurrent: @Sendable () async -> Bool = { true }
    ) async -> AppActorCustomerInfo? {
        guard !isSyncing else { return nil }
        if !force, let lastSyncedAt, now.timeIntervalSince(lastSyncedAt) < minimumSyncInterval {
            return nil
        }

        isSyncing = true
        defer { isSyncing = false }

        async let fetchedStatuses = statusProvider.collectStatusSnapshots(
            subscriptionGroupIds: knownGroupIds,
            expectedAppAccountToken: expectedAppAccountToken
        )
        async let fetchedRevoked = silentSyncFetcher.revokedTransactions(
            expectedAppAccountToken: expectedAppAccountToken
        )
        let snapshots = await fetchedStatuses
        let revokedTransactions = await fetchedRevoked

        let previousFingerprints = loadFingerprints(appUserId: appUserId)
        let changedStatusSnapshots = Self.changedSnapshots(snapshots, previousFingerprints: previousFingerprints)

        var unledgeredRevoked: [AppActorSilentSyncTransaction] = []
        for revoked in revokedTransactions {
            let revokedLedgerKey = AppActorPaymentQueueItem.makeLedgerKey(
                appUserId: appUserId,
                transactionId: revoked.transactionId,
                isRevoked: true
            )
            if let processor {
                if await processor.isPostedInLedger(key: revokedLedgerKey) {
                    continue
                }
            }
            unledgeredRevoked.append(revoked)
        }

        // Deduplicate transaction items by transactionId
        var seenTxIds = Set<String>()
        var restoreItems: [AppActorRestoreTransactionItem] = []

        for snapshot in changedStatusSnapshots where seenTxIds.insert(snapshot.transactionId).inserted {
            restoreItems.append(
                AppActorRestoreTransactionItem(
                    transactionId: snapshot.transactionId,
                    jwsRepresentation: snapshot.jwsRepresentation
                )
            )
        }
        for revoked in unledgeredRevoked where seenTxIds.insert(revoked.transactionId).inserted {
            restoreItems.append(
                AppActorRestoreTransactionItem(
                    transactionId: revoked.transactionId,
                    jwsRepresentation: revoked.jwsRepresentation
                )
            )
        }

        guard !restoreItems.isEmpty else {
            lastSyncedAt = now
            return nil
        }

        let appTransaction = await silentSyncFetcher.appTransaction()
        let context = AppActorClientPurchaseContext.foregroundSync()
        let cappedItems = Array(restoreItems.prefix(AppActor.restoreBulkTransactionLimit))
        let request = AppActorRestoreRequest(
            appUserId: appUserId,
            sourceIntent: "sync",
            transactions: cappedItems,
            signedAppTransactionInfo: appTransaction?.jwsRepresentation,
            clientPurchaseAttemptStartedAt: context.clientPurchaseAttemptStartedAtString,
            clientObservedAt: context.clientObservedAtString,
            clientDeliverySource: context.clientDeliverySource.rawValue,
            clientPurchaseAttemptId: context.clientPurchaseAttemptId,
            sdkOriginated: context.sdkOriginated,
            sdkVersion: context.sdkVersion
        )

        do {
            let result = try await client.postRestore(request)
            guard await isIdentityCurrent() else {
                Log.storeKit.debug("Discarding webhook-less subscription sync result after identity/session change")
                return nil
            }
            lastSyncedAt = now

            let settledTransactionIds = result.recordedTransactionIds.union(result.conflictTransactionIds)
            var nextFingerprints = previousFingerprints
            for snapshot in changedStatusSnapshots where settledTransactionIds.contains(snapshot.transactionId) {
                nextFingerprints[snapshot.originalTransactionId] = snapshot.fingerprint
            }
            saveFingerprints(nextFingerprints, appUserId: appUserId)

            if let processor {
                let recordedRevokedLedgerKeys = unledgeredRevoked
                    .filter { settledTransactionIds.contains($0.transactionId) }
                    .map {
                        AppActorPaymentQueueItem.makeLedgerKey(
                            appUserId: appUserId,
                            transactionId: $0.transactionId,
                            isRevoked: true
                        )
                    }
                if !recordedRevokedLedgerKeys.isEmpty {
                    await processor.markPostedAndReconcile(keys: recordedRevokedLedgerKeys)
                }
            }

            let verification = AppActorVerificationResult.from(signatureVerified: result.signatureVerified)
            let updatedCustomer = result.customerInfo.withVerification(verification)
            await customerManager.seedCache(
                info: updatedCustomer,
                eTag: result.customerETag,
                appUserId: appUserId,
                verified: result.signatureVerified
            )
            Log.storeKit.info(
                "Webhook-less subscription sync completed (\(changedStatusSnapshots.count) status change(s), \(unledgeredRevoked.count) revocation(s))"
            )
            return updatedCustomer
        } catch is CancellationError {
            return nil
        } catch {
            Log.storeKit.warn("Webhook-less subscription sync deferred: \(error.localizedDescription)")
            return nil
        }
    }

    private func loadFingerprints(appUserId: String) -> [String: String] {
        guard let raw = storage.string(forKey: Self.fingerprintsStorageKey(appUserId: appUserId)),
              let decoded = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) else {
            return [:]
        }
        return decoded
    }

    private func saveFingerprints(_ fingerprints: [String: String], appUserId: String) {
        guard let data = try? JSONEncoder().encode(fingerprints),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        storage.set(json, forKey: Self.fingerprintsStorageKey(appUserId: appUserId))
    }
}
