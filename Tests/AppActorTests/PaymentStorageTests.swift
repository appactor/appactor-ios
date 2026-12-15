import XCTest
@testable import AppActor

final class PaymentStorageTests: XCTestCase {

    private var defaults: UserDefaults!
    private var storage: AppActorUserDefaultsPaymentStorage!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "com.appactor.payment.tests")!
        defaults.removePersistentDomain(forName: "com.appactor.payment.tests")
        storage = AppActorUserDefaultsPaymentStorage(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "com.appactor.payment.tests")
        super.tearDown()
    }

    func testColdLaunchUsesOnlyItsProjectQueueAndDeliveryFingerprints() async throws {
        let client = MockPaymentClient()
        let orphan = AppActorCustomerAttributesManager(storage: storage)
        try orphan.enqueueAttributes(appUserId: "ownerless", attributes: ["tier": "legacy"])
        let first = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_first")
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        let a = AppActorCustomerAttributesManager(storage: first)
        try a.enqueueAttributes(appUserId: "same", attributes: ["tier": "private"])
        try a.enqueueIntegrationIdentifier(appUserId: "same", key: "gclid", value: "private-click")
        try a.enqueueAttribution(appUserId: "same", attribution: AppActorAttribution(provider: "custom"))
        first.setAutomaticProfileContextFingerprint("profile-a", appUserId: "same")
        let device = AppActorPaymentStorageKey.deviceIdentifiersFingerprintPrefix + "same"
        first.set("device-a", forKey: device)

        func reopen(_ key: String) -> AppActorAttributeScopedStorage {
            AppActorAttributeScopedStorage(base: AppActorUserDefaultsPaymentStorage(defaults: defaults), apiKey: key)
        }
        let second = reopen("pk_second")
        let b = AppActorCustomerAttributesManager(storage: second, client: client)
        XCTAssertTrue(b.pendingUserIds().isEmpty)
        XCTAssertNil(second.automaticProfileContextFingerprint(appUserId: "same"))
        XCTAssertNil(second.string(forKey: device))
        try await b.flush(appUserId: "same")
        XCTAssertTrue(client.patchAttributesCalls.isEmpty)
        XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
        XCTAssertTrue(client.patchAttributionCalls.isEmpty)
        b.resetToDefaultStorage(clearQueue: true)
        let again = reopen("pk_first")
        let relaunched = AppActorCustomerAttributesManager(storage: again, client: client)
        XCTAssertEqual(relaunched.pendingUserIds(), ["same"])
        XCTAssertEqual(again.automaticProfileContextFingerprint(appUserId: "same"), "profile-a")
        XCTAssertEqual(again.string(forKey: device), "device-a")
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.contains("pk_first") })
        try await relaunched.flush(appUserId: "same")
        XCTAssertEqual(client.patchAttributesCalls.first?.request.attributes["tier"], .string("private"))
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.first?.request.integrationIdentifiers["gclid"], "private-click")
        XCTAssertEqual(client.patchAttributionCalls.first?.request.attribution.provider, "custom")
    }

    func testPreconfigureWritesAreStagedOnlyForThisLaunch() throws {
        storage.setAppUserId("same")
        let manager = AppActorCustomerAttributesManager()
        try manager.enqueueAttributes(appUserId: "same", attributes: ["new": "staged"])
        let first = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_first")
        let queued = AppActorCustomerAttributesManager(storage: first)
        try queued.enqueueAttributes(appUserId: "same", attributes: ["old": "offline"])
        manager.updateDependencies(storage: first, client: MockPaymentClient())
        XCTAssertEqual(manager.pendingBucket(appUserId: "same")?.attributes, ["old": "offline", "new": "staged"])
        let second = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_second")
        manager.updateDependencies(storage: second, client: MockPaymentClient())
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
    }

    func testStagedWritesCannotFollowAStoredIdentityToAnotherAccount() async throws {
        let manager = AppActorCustomerAttributesManager()
        let client = MockPaymentClient()
        try manager.enqueueIntegrationIdentifier(appUserId: "alice", key: "gclid", value: "private")
        storage.setAppUserId("bob")
        let second = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_second")
        manager.updateDependencies(storage: second, client: client)
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
        for id in ["alice", "bob"] { try await manager.flush(appUserId: id) }
        XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
    }

    func testStagedAndOfflineQueuesMergeWithinCapsRetainingConsentAndDeletes() throws {
        storage.setAppUserId("same")
        let project = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_full")
        let queued = AppActorCustomerAttributesManager(storage: project)
        let full = Dictionary(uniqueKeysWithValues: (0..<100).map { ("field_\($0)", AppActorAttributeValue.bool(false)) })
        try queued.enqueueAttributes(appUserId: "same", attributes: full)
        for index in 0..<50 {
            try queued.enqueueIntegrationIdentifier(appUserId: "same", key: "id_\(index)", value: "v")
        }
        let manager = AppActorCustomerAttributesManager()
        try manager.enqueueAttributes(appUserId: "same", attributes: [AppActorAttributeKey.adUserData: .bool(false)])
        try manager.unsetIntegrationIdentifier(appUserId: "same", key: "idfa")
        try manager.enqueueIntegrationIdentifier(appUserId: "same", key: "gclid", value: "new")
        manager.updateDependencies(storage: project, client: MockPaymentClient())
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "same"))
        XCTAssertEqual(bucket.attributes.count, 100)
        XCTAssertEqual(bucket.attributes[AppActorAttributeKey.adUserData], .bool(false))
        XCTAssertEqual(bucket.integrationIdentifiers.count, 49)
        XCTAssertEqual(bucket.unsetIntegrationIdentifierKeys, ["idfa"])
        XCTAssertEqual(bucket.integrationIdentifiers["gclid"], "new")
        try manager.enqueueIntegrationIdentifier(appUserId: "same", key: "gclid", value: "updated")
    }

    func testFullDeleteQueuesKeepConsentWithdrawalAndOlderIDFADeletes() throws {
        storage.setAppUserId("same")
        let project = AppActorAttributeScopedStorage(base: storage, apiKey: "pk_deletes")
        let queued = AppActorCustomerAttributesManager(storage: project)
        let keys = [AppActorAttributeKey.idfa] + (0..<99).map { "field_\($0)" }
        try queued.enqueueAttributes(appUserId: "same", attributes: [:], unsetKeys: keys)
        try queued.unsetIntegrationIdentifier(appUserId: "same", key: "ios_ifa")
        let manager = AppActorCustomerAttributesManager()
        try manager.enqueueAttributes(
            appUserId: "same", attributes: [AppActorAttributeKey.adUserData: .bool(false)], unsetKeys: ["new"]
        )
        for index in 0..<50 {
            try manager.unsetIntegrationIdentifier(appUserId: "same", key: "id_\(index)")
        }
        manager.updateDependencies(storage: project, client: MockPaymentClient())
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "same"))
        XCTAssertEqual(bucket.attributes[AppActorAttributeKey.adUserData], .bool(false))
        XCTAssertEqual(bucket.unsetAttributeKeys.count, 99)
        XCTAssertTrue(bucket.unsetAttributeKeys.contains(AppActorAttributeKey.idfa))
        XCTAssertEqual(bucket.unsetIntegrationIdentifierKeys.count, 50)
        XCTAssertTrue(bucket.unsetIntegrationIdentifierKeys.contains("ios_ifa"))
    }

    // MARK: - App User ID

    func testCurrentAppUserIdIsNilInitially() {
        XCTAssertNil(storage.currentAppUserId)
    }

    func testGenerateAnonymousAppUserId() {
        let id = storage.generateAnonymousAppUserId()
        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
    }

    func testAnonymousAppUserIdMatchesUUIDv4Format() {
        let id = storage.generateAnonymousAppUserId()

        // Must be exactly: appactor-anon-<lowercased-uuid>
        // UUID format: 8-4-4-4-12 hex chars
        let pattern = #"^appactor-anon-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        let match = regex.firstMatch(in: id, range: range)

        XCTAssertNotNil(match, "Anon ID '\(id)' must match appactor-anon-<uuid-v4-lowercase>")
    }

    func testEnsureAppUserIdGeneratesIfMissing() {
        let id = storage.ensureAppUserId()
        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
    }

    func testEnsureAppUserIdReturnsExisting() {
        storage.setAppUserId("user_123")
        let id = storage.ensureAppUserId()
        XCTAssertEqual(id, "user_123")
    }

    func testSetAppUserId() {
        storage.setAppUserId("custom_user")
        XCTAssertEqual(storage.currentAppUserId, "custom_user")
    }

    func testResolveAppUserIdPrefersExplicitValue() {
        let resolved = storage.resolveAppUserId(explicit: "custom_user")
        XCTAssertEqual(resolved, "custom_user")
        XCTAssertEqual(storage.currentAppUserId, "custom_user")
    }

    func testResolveAppUserIdTreatsWhitespaceExplicitValueAsMissingAndReusesCachedValue() {
        storage.setAppUserId("cached_user")

        let resolved = storage.resolveAppUserId(explicit: "   ")

        XCTAssertEqual(resolved, "cached_user")
        XCTAssertEqual(storage.currentAppUserId, "cached_user")
    }

    func testResolveAppUserIdTreatsWhitespaceExplicitValueAsMissingAndGeneratesAnonymousValue() {
        let resolved = storage.resolveAppUserId(explicit: "   ")

        XCTAssertTrue(resolved.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, resolved)
    }

    func testResolvingAPlaceholderKeepsTheAnonymousIdAndDropsASignedInOne() {
        let anonymous = storage.generateAnonymousAppUserId()
        let token = storage.ensureAppAccountToken()
        XCTAssertEqual(storage.resolveAppUserId(explicit: "null"), anonymous)
        XCTAssertEqual(storage.appAccountToken, token)

        storage.setAppUserId("user_42")
        let resolved = storage.resolveAppUserId(explicit: " Guest ")
        XCTAssertTrue(resolved.hasPrefix("appactor-anon-"))
        XCTAssertNotEqual(resolved, anonymous)
        XCTAssertEqual(storage.currentAppUserId, resolved)
        XCTAssertNil(storage.appAccountToken)
    }

    func testEnsureAppUserIdReplacesAStoredIdTheServerRejects() {
        storage.setAppUserId("guest")
        storage.ensureAppAccountToken()

        let id = storage.ensureAppUserId()

        XCTAssertTrue(id.hasPrefix("appactor-anon-"))
        XCTAssertEqual(storage.currentAppUserId, id)
        XCTAssertNil(storage.appAccountToken)
    }

    func testPaymentConfigurationTreatsWhitespaceAppUserIdAsOmitted() {
        let config = AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "   ")

        XCTAssertNil(config.appUserId)
    }

    /// Blank as the server trims: U+FEFF goes, U+0085 stays (and is a valid ID there).
    func testBlankAppUserIdFollowsTheServerTrim() {
        XCTAssertNil(AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "\u{FEFF} ").appUserId)
        XCTAssertEqual(AppActorPaymentConfiguration(apiKey: "pk_test_123", appUserId: "\u{85}").appUserId, "\u{85}")
        XCTAssertEqual(storage.resolveAppUserId(explicit: "\u{85}"), "\u{85}")
    }

    // MARK: - Legacy Identity Cleanup

    func testClearLegacyIdentityStateRemovesLegacyKeys() {
        storage.set("legacy-server", forKey: AppActorPaymentStorageKey.legacyServerUserId)
        storage.set("1", forKey: AppActorPaymentStorageKey.legacyNeedsReidentify)

        storage.clearLegacyIdentityState()

        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyServerUserId))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyNeedsReidentify))
    }

    // MARK: - appAccountToken per identity

    func testResolvingADifferentExplicitIdRotatesTheAppAccountToken() {
        storage.setAppUserId("user_a")
        let tokenA = storage.ensureAppAccountToken()

        storage.resolveAppUserId(explicit: "user_b")

        XCTAssertNil(storage.appAccountToken)
        XCTAssertNotEqual(storage.ensureAppAccountToken(), tokenA)
    }

    func testResolvingTheSameExplicitIdKeepsTheAppAccountToken() {
        storage.setAppUserId("user_a")
        let tokenA = storage.ensureAppAccountToken()

        storage.resolveAppUserId(explicit: "user_a")

        XCTAssertEqual(storage.appAccountToken, tokenA)
    }

    // MARK: - Last Request ID

    func testLastRequestIdIsNilInitially() {
        XCTAssertNil(storage.lastRequestId)
    }

    func testSetLastRequestId() {
        storage.setLastRequestId("req_abc123")
        XCTAssertEqual(storage.lastRequestId, "req_abc123")
    }

    // MARK: - Clear All

    func testClearAllKeepsLastRequestId() {
        storage.setAppUserId("user")
        storage.set("legacy-server", forKey: AppActorPaymentStorageKey.legacyServerUserId)
        storage.set("{}", forKey: AppActorPaymentStorageKey.pendingPurchaseContexts)
        storage.setLastRequestId("req_xyz")

        storage.clearAll()

        XCTAssertNil(storage.currentAppUserId)
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.legacyServerUserId))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.pendingPurchaseContexts))
        XCTAssertEqual(storage.lastRequestId, "req_xyz", "lastRequestId should survive clearAll")
    }
}
