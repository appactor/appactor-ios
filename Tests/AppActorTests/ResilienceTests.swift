import XCTest
@testable import AppActor

final class ResilienceTests: XCTestCase {
    func testLoginHistoryIsOwnerScopedAndClearedWithIdentity() {
        let storage = InMemoryPaymentStorage()
        storage.setAppUserId("anon")
        let first = storage.ensureAppAccountToken()
        storage.setAppUserId("user")
        storage.bindLoginToken(to: "user")
        let owner = storage.appAccountToken
        func eligible(_ token: UUID?) -> Bool {
            AppActorStoreKitEntitlementChecker.isTransactionEligible(
                revocationDate: nil, isUpgraded: false, expirationDate: nil,
                transactionAppAccountToken: token, expectedAppAccountToken: owner,
                previousTokens: storage.previousTokens(for: owner))
        }
        XCTAssertTrue(eligible(nil))
        XCTAssertTrue(eligible(owner))
        XCTAssertTrue(eligible(first))
        XCTAssertFalse(eligible(UUID()))
        XCTAssertTrue(storage.previousTokens(for: UUID()).isEmpty)
        storage.clearAppAccountToken()
        XCTAssertFalse(eligible(first))
    }

    func testSubscriptionExpiresOfflineAndPreservesWireGrant() throws {
        let expiry = Date(timeIntervalSince1970: 100)
        let sub = AppActorSubscriptionInfo(productIdentifier: "p", isActive: true, expiresDate: expiry)
        XCTAssertTrue(sub.isActive(at: expiry.addingTimeInterval(-1)))
        XCTAssertFalse(sub.isActive(at: expiry))
        XCTAssertFalse(sub.isActive)
        XCTAssertEqual(try JSONDecoder().decode(AppActorSubscriptionInfo.self, from: JSONEncoder().encode(sub)), sub)
        for status in ["grace", "grace_period"] {
            let grace = AppActorSubscriptionInfo(productIdentifier: "p", isActive: true,
                expiresDate: expiry, status: status, gracePeriodExpiresAt: expiry.addingTimeInterval(10))
            XCTAssertTrue(grace.isInGracePeriod)
            XCTAssertTrue(grace.isActive(at: expiry))
            XCTAssertFalse(grace.isActive(at: expiry.addingTimeInterval(10)))
        }
        XCTAssertFalse(AppActorSubscriptionInfo(productIdentifier: "p", isActive: true, status: "revoked").isActive)
    }

    func testCacheMigrationPreservesCiphertextAndExcludesBackup() throws {
        XCTAssertTrue(AppActorCacheDiskStore.defaultDirectory.path.hasSuffix("/Application Support/appactor/http-cache-v2"))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("old")
        let new = root.appendingPathComponent("new")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: old.appendingPathComponent("item.cache"))
        _ = AppActorCacheDiskStore(directory: new, legacyDirectory: old)
        XCTAssertEqual(try new.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("item.cache")), bytes)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
    }

    func testConcurrentFlushAndMissingIdentifier() async throws {
        let client = MockPaymentClient()
        client.deleteIntegrationIdentifierHandler = { _, _ in
            try await Task.sleep(nanoseconds: 20_000_000)
            throw AppActorError.serverError(httpStatus: 404, code: "missing", message: nil, details: nil, requestId: nil)
        }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: client)
        try manager.unsetIntegrationIdentifier(appUserId: "u", key: "provider")
        async let first: Void = manager.flush(appUserId: "u")
        async let second: Void = manager.flush(appUserId: "u")
        _ = try await (first, second)
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.count, 1)
        XCTAssertNil(manager.pendingBucket(appUserId: "u"))
    }

    func testRateLimitAllowsManagerFallback() {
        XCTAssertTrue(AppActorError.serverError(httpStatus: 429, code: nil, message: nil,
            details: nil, requestId: nil).isNetworkOrServerError)
    }

    func testConcurrentLoggingAndParsing() {
        let saved = AppActorLogger.level
        defer { AppActorLogger.level = saved }
        DispatchQueue.concurrentPerform(iterations: 50) { i in
            AppActorLogger.level = i.isMultiple(of: 2) ? .default : .verbose
            _ = AppActorLogger.level
            XCTAssertNotNil(AppActorCustomerDateParser.date(from: "2026-01-01T00:00:00.123Z"))
        }
    }
}
