import Foundation
import StoreKit

/// Protocol for checking active entitlements via StoreKit 2.
/// Enables mocking in tests (real SK2 transactions aren't available in unit tests).
protocol AppActorStoreKitEntitlementCheckerProtocol: Sendable {
    /// Returns `true` if there is at least one active, verified entitlement for `expectedAppAccountToken`.
    func hasActiveEntitlement(expectedAppAccountToken: UUID?) async -> Bool
    /// Returns the set of product IDs with active, verified entitlements for `expectedAppAccountToken`.
    func activeProductIds(expectedAppAccountToken: UUID?) async -> Set<String>
}

/// Default implementation that reads `Transaction.currentEntitlements`.
struct AppActorStoreKitEntitlementChecker: AppActorStoreKitEntitlementCheckerProtocol {
    var storage: (any AppActorPaymentStorage)? = nil

    func hasActiveEntitlement(expectedAppAccountToken: UUID?) async -> Bool {
        let previous = storage?.previousTokens(for: expectedAppAccountToken) ?? []
        let now = AppActorClock.calibratedNow()
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               Self.isTransactionEligible(
                   revocationDate: txn.revocationDate,
                   isUpgraded: txn.isUpgraded,
                   expirationDate: txn.expirationDate,
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken,
                   previousTokens: previous,
                   now: now
               ) {
                return true
            }
        }
        return false
    }

    func activeProductIds(expectedAppAccountToken: UUID?) async -> Set<String> {
        let previous = storage?.previousTokens(for: expectedAppAccountToken) ?? []
        let now = AppActorClock.calibratedNow()
        var ids = Set<String>()
        for await result in Transaction.currentEntitlements {
            if case .verified(let txn) = result,
               Self.isTransactionEligible(
                   revocationDate: txn.revocationDate,
                   isUpgraded: txn.isUpgraded,
                   expirationDate: txn.expirationDate,
                   transactionAppAccountToken: txn.appAccountToken,
                   expectedAppAccountToken: expectedAppAccountToken,
                   previousTokens: previous,
                   now: now
               ) {
                ids.insert(txn.productID)
            }
        }
        return ids
    }

    /// Returns whether a verified StoreKit 2 entitlement transaction belongs to the current user
    /// and is non-revoked, non-upgraded, and unexpired at `now`.
    static func isTransactionEligible(
        revocationDate: Date?,
        isUpgraded: Bool,
        expirationDate: Date?,
        transactionAppAccountToken: UUID?,
        expectedAppAccountToken: UUID?,
        previousTokens: Set<UUID> = [],
        now: Date = AppActorClock.calibratedNow()
    ) -> Bool {
        guard revocationDate == nil, !isUpgraded else {
            return false
        }
        if let expirationDate, expirationDate <= now {
            return false
        }
        if let expectedAppAccountToken, let transactionAppAccountToken {
            return transactionAppAccountToken == expectedAppAccountToken || previousTokens.contains(transactionAppAccountToken)
        }
        return true
    }
}
