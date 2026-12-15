import XCTest
@testable import AppActor

@MainActor
final class CustomerAttributesTests: XCTestCase {
    func testCustomAttributeDeleteCannotAcknowledgeAnIDFAIntegration() async throws {
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
        try manager.enqueueIntegrationIdentifier(appUserId: "u", key: "ifa", value: UUID().uuidString)
        try await manager.flush(appUserId: "u")
        try manager.enqueueAttributes(appUserId: "u", attributes: [:], unsetKeys: ["ifa"])
        try await manager.flush(appUserId: "u")
        let revoked = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "denied" })
        try await revoked.flush(appUserId: "u")
        XCTAssertEqual(client.deleteAttributeCalls.map(\.key), ["ifa"])
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.map(\.key), ["ifa"])
        XCTAssertTrue(revoked.pendingUserIds().isEmpty)
    }

    func testLegacyReconciliationOverflowCannotBlockConsentOrDeletes() throws {
        // 0.3.7 could add an ATT flag and IDFA deletes to an already full queue.
        var legacy = AppActorCustomerAttributesManager.PendingState()
        let bucket = AppActorCustomerAttributesManager.PendingBucket(
            attributes: Dictionary(uniqueKeysWithValues: (0..<100).map { ("k\($0)", .bool(true)) }),
            unsetAttributeKeys: ["$idfa"],
            integrationIdentifiers: Dictionary(uniqueKeysWithValues: (0..<50).map { ("id\($0)", "v") }),
            unsetIntegrationIdentifierKeys: ["ifa"]
        )
        legacy.buckets = ["consent": bucket, "deletion": bucket]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        storage.set(String(decoding: try encoder.encode(legacy), as: UTF8.self),
                    forKey: AppActorPaymentStorageKey.customerAttributesQueue)
        let manager = AppActorCustomerAttributesManager(storage: storage)
        XCTAssertNoThrow(try manager.enqueueAttributes(appUserId: "consent", attributes: ["$adUserData": false]))
        XCTAssertNoThrow(try manager.unsetIntegrationIdentifier(appUserId: "deletion", key: "ios_ifa"))
        for id in ["consent", "deletion"] {
            let fixed = try XCTUnwrap(manager.pendingBucket(appUserId: id))
            XCTAssertEqual(fixed.attributes.count + fixed.unsetAttributeKeys.count, 100)
            XCTAssertEqual(fixed.integrationIdentifiers.count + fixed.unsetIntegrationIdentifierKeys.count, 50)
            XCTAssertTrue(fixed.unsetAttributeKeys.contains("$idfa"))
            XCTAssertTrue(fixed.unsetIntegrationIdentifierKeys.contains("ifa"))
        }
    }

    func testFoldWithFullIdentifierQueueCannotReplayOlderConsent() throws {
        let manager = AppActorCustomerAttributesManager(storage: storage)
        try manager.enqueueAttributes(appUserId: "zuser", attributes: ["$adUserData": true])
        for i in 0..<50 {
            try manager.enqueueIntegrationIdentifier(appUserId: "zuser", key: "id\(i)", value: "v")
        }
        try manager.enqueueAttributes(appUserId: "anon", attributes: ["$adUserData": false])
        try manager.enqueueIntegrationIdentifier(appUserId: "anon", key: "new", value: "v")
        manager.moveQueuedMutations(from: "anon", to: "zuser")
        XCTAssertEqual(manager.pendingBucket(appUserId: "zuser")?.attributes["$adUserData"], false)
        XCTAssertNil(manager.pendingBucket(appUserId: "anon")?.attributes["$adUserData"])
    }

    func testUndeterminedProfileDoesNotRetainEveryAnonymousUser() throws {
        let manager = AppActorCustomerAttributesManager(storage: storage)
        for i in 0..<13 {
            try manager.enqueueAttributes(appUserId: "anon_\(i)", attributes: ["$attConsentStatus": "not_determined", "profile": "v"])
        }
        XCTAssertEqual(manager.pendingUserIds().count, 10)
        try manager.enqueueAttributes(appUserId: "u", attributes: ["$attConsentStatus": "denied"])
        try manager.enqueueAttributes(appUserId: "u", attributes: ["$attConsentStatus": "not_determined", "profile": "v"])
        XCTAssertEqual(manager.pendingBucket(appUserId: "u")?.attributes["$attConsentStatus"], "denied")
    }

    func testPrivacyQueueSurvivesUserChurnAndRelaunch() throws {
        let manager = AppActorCustomerAttributesManager(storage: storage)
        for user in 0..<13 {
            let id = "owner_\(user)"
            try manager.enqueueAttributes(appUserId: id, attributes: [
                "$attConsentStatus": "denied", "$adUserData": "false", "$adPersonalization": "false", "discard": "v"
            ], unsetKeys: ["$idfa", "$tcString"])
            for key in ["idfa", "ifa", "ios_ifa", "iosifa"] {
                try manager.unsetIntegrationIdentifier(appUserId: id, key: key)
            }
        }
        for user in 0..<12 {
            try manager.enqueueAttributes(appUserId: "anon_\(user)", attributes: ["profile": "v"])
        }
        let next = AppActorCustomerAttributesManager(storage: storage)
        for user in 0..<13 {
            let bucket = try XCTUnwrap(next.pendingBucket(appUserId: "owner_\(user)"))
            XCTAssertEqual(Set(bucket.attributes.keys), ["$attConsentStatus", "$adUserData", "$adPersonalization"])
            XCTAssertEqual(Set(bucket.unsetAttributeKeys), ["$idfa", "$tcString"])
            XCTAssertEqual(Set(bucket.unsetIntegrationIdentifierKeys), ["idfa", "ifa", "ios_ifa", "iosifa"])
        }
        XCTAssertEqual(next.pendingUserIds().filter { $0.hasPrefix("anon_") }.count, 10)
    }

    func testConsentMakesRoomAtBothQueueLimits() throws {
        let manager = appactor.customerAttributesManager
        try manager.enqueueAttributes(appUserId: "u", attributes: ["oldest": "v"])
        try manager.enqueueAttributes(appUserId: "u", attributes: Dictionary(
            uniqueKeysWithValues: (0..<99).map { ("a\($0)", .string("v")) }))
        for i in 0..<50 {
            try manager.enqueueIntegrationIdentifier(appUserId: "u", key: "k\(i)", value: "v")
        }
        XCTAssertNoThrow(try manager.enqueueAttributes(appUserId: "u", attributes: ["$adUserData": "false"], unsetKeys: ["$tcString"]))
        XCTAssertNoThrow(try manager.unsetIntegrationIdentifier(appUserId: "u", key: "ios_ifa"))
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "u"))
        XCTAssertNil(bucket.attributes["oldest"])
        XCTAssertEqual(bucket.attributes["$adUserData"], "false")
        XCTAssertEqual(bucket.attributes.count + bucket.unsetAttributeKeys.count, 100)
        XCTAssertTrue(bucket.unsetAttributeKeys.contains("$tcString"))
        XCTAssertEqual(bucket.integrationIdentifiers.count, 49)
        XCTAssertEqual(bucket.unsetIntegrationIdentifierKeys, ["ios_ifa"])
    }

    func testOfflineIDFAReconciliationStaysBoundedAndRetriesAfterRelaunch() async throws {
        let authorized = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
        let id = UUID().uuidString
        try authorized.enqueueAttributes(appUserId: "u", attributes: ["$idfa": .string(id)])
        try authorized.enqueueIntegrationIdentifier(appUserId: "u", key: "ifa", value: id)
        try await authorized.flush(appUserId: "u")
        let revoked = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "denied" })
        try revoked.enqueueAttributes(appUserId: "u", attributes: Dictionary(
            uniqueKeysWithValues: (0..<100).map { ("a\($0)", .string("v")) }))
        client.patchAttributesHandler = { _, _ in throw AppActorError.networkError(URLError(.notConnectedToInternet)) }
        try await revoked.flush(appUserId: "u")
        let bucket = try XCTUnwrap(revoked.pendingBucket(appUserId: "u"))
        XCTAssertEqual(bucket.attributes.count + bucket.unsetAttributeKeys.count, 100)
        XCTAssertNoThrow(try revoked.enqueueAttributes(appUserId: "u", attributes: ["$adPersonalization": "false"]))
        for i in 0..<12 { try revoked.enqueueAttributes(appUserId: "other\(i)", attributes: ["k": "v"]) }
        let raw = try XCTUnwrap(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        XCTAssertTrue(raw.contains("\"idfaKeys\":{\"u\":"))
        let next = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "denied" })
        client.patchAttributesHandler = nil
        client.deleteIntegrationIdentifierHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 400, code: nil, message: nil, details: nil, requestId: nil, isSignatureVerified: false)
        }
        _ = try? await next.flush(appUserId: "u")
        XCTAssertTrue(next.pendingUserIds().contains("u"))
        client.deleteIntegrationIdentifierHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 404, code: nil, message: nil, details: nil, requestId: nil)
        }
        try await next.flush(appUserId: "u")
        XCTAssertEqual(client.deleteAttributeCalls.map(\.key), ["$idfa"])
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.map(\.key), ["ifa", "ifa"])
        XCTAssertFalse(next.pendingUserIds().contains("u"))
    }


    private var appactor: AppActor!
    private var client: MockPaymentClient!
    private var storage: InMemoryPaymentStorage!

    override func setUp() {
        super.setUp()
        appactor = AppActor.shared
        client = MockPaymentClient()
        storage = InMemoryPaymentStorage()

        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)
    }

    override func tearDown() async throws {
        await appactor.reset()
        appactor = nil
        client = nil
        storage = nil
        try await super.tearDown()
    }

    private func waitForPatchAttributesCall(
        appUserId: String,
        matching predicate: @escaping ([String: AppActorAttributeValue]) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (appUserId: String, request: AppActorSetAttributesRequest) {
        for _ in 0..<100 {
            if let call = client.patchAttributesCalls.last(where: { call in
                call.appUserId == appUserId && predicate(call.request.attributes)
            }) {
                return call
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for patch attributes call for \(appUserId)", file: file, line: line)
        throw AppActorError.validationError("Timed out waiting for patch attributes call for \(appUserId)")
    }

    func testForegroundRevocationReconcilesDrainedIDsAndManualAuthorization() async throws {
        let user = storage.ensureAppUserId()
        let original = appactor.customerAttributesManager
        defer { appactor.paymentContext.customerAttributesManager = original }
        for status in ["denied", "restricted"] {
            let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
            appactor.paymentContext.customerAttributesManager = manager
            let id = UUID().uuidString
            try await appactor.setIntegrationIdentifier(.idfa, value: id)
            XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["$attConsentStatus": "authorized"])
            XCTAssertEqual(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers, ["idfa": id])
            try manager.enqueueAttributes(appUserId: "previous", attributes: ["$idfa": .string(id)])
            try await manager.flush(appUserId: "previous")
            XCTAssertNil(manager.pendingBucket(appUserId: user))
            XCTAssertEqual(Set(manager.pendingUserIds()), [user, "previous"])
            let revoked = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { status })
            appactor.paymentContext.customerAttributesManager = revoked
            await appactor.runForegroundMaintenance(force: true)
            for target in [user, "previous"] {
                let last = client.patchAttributesCalls.last { $0.appUserId == target }
                XCTAssertEqual(last?.request.attributes["$attConsentStatus"], .string(status))
            }
            XCTAssertEqual(client.deleteIntegrationIdentifierCalls.last?.key, "idfa")
            XCTAssertEqual(client.deleteAttributeCalls.last?.key, "$idfa")
            XCTAssertTrue(revoked.pendingUserIds().isEmpty)
        }
    }

    func testATTDecisionWhileBootstrapStillRunningRefreshesProfile() async throws {
        let original = appactor.customerAttributesManager
        defer { appactor.paymentContext.customerAttributesManager = original }
        appactor.isBootstrapComplete = false
        appactor.paymentContext.customerAttributesManager = AppActorCustomerAttributesManager(
            storage: storage, client: client, trackingStatus: { "not_determined" }
        )
        try await appactor.collectAutomaticProfileContext()
        appactor.paymentContext.customerAttributesManager = AppActorCustomerAttributesManager(
            storage: storage, client: client, trackingStatus: { "authorized" }
        )
        appactor.handleDidBecomeActive()
        await appactor.profileContextSyncTask?.value
        XCTAssertEqual(client.patchAttributesCalls.map { $0.request.attributes["$attConsentStatus"] },
                       [.string("not_determined"), .string("authorized")])
    }

    func testProfileHardwareAndLocaleLimits() async throws {
        XCTAssertEqual(AppActor.normalizedLocale("en_US@calendar=gregorian;numbers=arab"), "en_US")
        XCTAssertEqual(AppActor.normalizedLocale("zh-Hant-TW"), "zh-Hant-TW")
        XCTAssertLessThanOrEqual(AppActor.normalizedLocale("en-GB-x-" + String(repeating: "x", count: 50)).utf16.count, 32)
        XCTAssertNotNil(AppActor.systemString("hw.machine"))
        let build = try XCTUnwrap(AppActor.systemString("kern.osversion"))
        try await appactor.collectAutomaticProfileContext()
        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes["$osBuild"], .string(build))
        XCTAssertEqual(attributes["$deviceModel"], .string(try XCTUnwrap(AppActor.deviceModelName)))
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            XCTAssertEqual(AppActor.deviceModelName, model)
        }
        #endif
    }

    func testConsentIsAtomicAndPartial() async throws {
        for key in ["$manufacturer", "$osBuild", "$osApiLevel", "$limitAdTracking", "$tcString", "$adUserData", "$adPersonalization"] {
            try AppActorAttributeKey.validateReserved(key)
            XCTAssertThrowsError(try AppActorAttributeKey.validateCustom(key))
        }
        try await appactor.setAdConsent(adUserData: true, adPersonalization: false, tcString: "CO.test")
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes,
                       ["$adUserData": true, "$adPersonalization": false, "$tcString": "CO.test"])
        try await appactor.setAdConsent(adUserData: false)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["$adUserData": false])
        for invalid in [" ", "a\u{200B}b", "a\u{85}b", "a\u{feff}b", "a\u{1c}b", String(repeating: "a", count: 1025)] {
            do {
                try await appactor.setAdConsent(adUserData: true, tcString: invalid)
                XCTFail("Invalid consent accepted")
            } catch {}
        }
        XCTAssertEqual(client.patchAttributesCalls.count, 2)
    }

    func testReceiptWaitsForASAAndPendingIdentifiers() async throws {
        let user = storage.ensureAppUserId()
        let queue = InMemoryPaymentQueueStore()
        let processor = appactor.makePaymentProcessor(store: queue, client: client)
        let (stream, release) = AsyncStream<Void>.makeStream()
        appactor.asaTask = Task { for await _ in stream {} }
        try appactor.customerAttributesManager.enqueueAttributes(appUserId: user, attributes: ["tier": "free"])
        try appactor.customerAttributesManager.enqueueIntegrationIdentifier(appUserId: user, key: "gclid", value: "click")
        queue.upsert(AppActorPaymentQueueItem(
            key: "apple:12345", bundleId: "test", environment: "sandbox", transactionId: "12345", jws: "jws",
            appUserId: user, productId: "monthly", originalTransactionId: "12345", storefront: "USA",
            offeringId: nil, packageId: nil, phase: .needsPost, attemptCount: 0, nextRetryAt: Date(),
            firstSeenAt: Date(), lastSeenAt: Date(), lastError: nil, sources: [.purchase], claimedAt: nil
        ))
        let drain = Task { await processor.drainAll() }
        for _ in 0..<100 where client.patchIntegrationIdentifiersCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.patchAttributesCalls.count, 1)
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.count, 1)
        XCTAssertTrue(client.postReceiptCalls.isEmpty)
        let (writes, finishWrite) = AsyncStream<Void>.makeStream()
        client.patchIntegrationIdentifiersHandler = { _, _ in
            for await _ in writes {}
            return AppActorMutationResult(requestId: "late")
        }
        let lateWrite = Task { try await appactor.setIntegrationIdentifier(.gbraid, value: "late") }
        for _ in 0..<100 where client.patchIntegrationIdentifiersCalls.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.count, 2)
        release.finish()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(client.postReceiptCalls.isEmpty)
        finishWrite.finish()
        try await lateWrite.value
        await drain.value
        XCTAssertEqual(client.postReceiptCalls.count, 1)
        await processor.stop()
    }

    func testHungASAHasBoundedWaitWithoutCancellingUpload() async throws {
        let (stream, release) = AsyncStream<Void>.makeStream()
        appactor.asaTask = Task { for await _ in stream {} }
        let start = ContinuousClock.now
        await appactor.prepareReceipt(appUserId: storage.ensureAppUserId(), timeout: .milliseconds(30))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertFalse(try XCTUnwrap(appactor.asaTask).isCancelled)
        release.finish()
    }

    func testAttributeDTOEncodesJSONCompatibleValues() throws {
        let date = Date(timeIntervalSince1970: 0)
        let request = AppActorSetAttributesRequest(attributes: [
            "name": .string("Ada"),
            "age": .number(42),
            "subscriber": .bool(true),
            "created_at": .date(date),
            "tags": .array([.string("ios"), .string("watch")]),
            "flags": .array([.bool(true), .bool(false)]),
        ])

        let data = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let attributes = try XCTUnwrap(object["attributes"] as? [String: Any])

        XCTAssertEqual(attributes["name"] as? String, "Ada")
        XCTAssertEqual(attributes["age"] as? Double, 42)
        XCTAssertEqual(attributes["subscriber"] as? Bool, true)
        let createdAt = try XCTUnwrap(attributes["created_at"] as? [String: Any])
        XCTAssertEqual(createdAt["value"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(createdAt["valueType"] as? String, "date")
        let tags = try XCTUnwrap(attributes["tags"] as? [Any])
        XCTAssertEqual(tags[0] as? String, "ios")
        XCTAssertEqual(tags[1] as? String, "watch")
        let flags = try XCTUnwrap(attributes["flags"] as? [Any])
        XCTAssertEqual(flags[0] as? Bool, true)
        XCTAssertEqual(flags[1] as? Bool, false)
    }

    func testAttributeValueDecodesDateEnvelopeFromPluginPayload() throws {
        let data = #"{"value":"1970-01-01T00:00:00.000Z","valueType":"date"}"#.data(using: .utf8)!
        let value = try JSONDecoder().decode(AppActorAttributeValue.self, from: data)

        XCTAssertEqual(value, .date(Date(timeIntervalSince1970: 0)))
    }

    func testAttributionConvenienceFieldsEncodeCanonicalBackendKeys() throws {
        let attribution = AppActorAttribution(
            network: "apple_search_ads",
            source: "search",
            medium: "paid",
            campaign: "Launch",
            adGroup: "Brand",
            ad: "Hero",
            keyword: "watch faces",
            creative: "Video",
            clickId: "click-123"
        )

        let data = try JSONEncoder().encode(attribution)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["provider"] as? String, "apple_search_ads")
        XCTAssertEqual(object["network"] as? String, "apple_search_ads")
        XCTAssertEqual(object["source"] as? String, "search")
        XCTAssertEqual(object["medium"] as? String, "paid")
        XCTAssertEqual(object["campaign"] as? String, "Launch")
        XCTAssertEqual(object["ad_group"] as? String, "Brand")
        XCTAssertEqual(object["ad"] as? String, "Hero")
        XCTAssertEqual(object["keyword"] as? String, "watch faces")
        XCTAssertEqual(object["creative"] as? String, "Video")
        XCTAssertEqual(object["click_id"] as? String, "click-123")
    }

    func testCustomKeysRejectReservedPrefixesAndHelpersMapReservedKeys() async throws {
        try await appactor.setEmail("ada@example.com")

        let call = try XCTUnwrap(client.patchAttributesCalls.last)
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.email], .string("ada@example.com"))

        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("$email", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("appactor.plan", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("integration.adjust_id", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("appVersion", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("platform", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("userCountry", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("bad key", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("bad/key", value: "bad")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttributes([AppActorAttributeKey.appVersion: "1.2.3"])) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testAttributeArraysRejectMixedValuesAndDates() async throws {
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("mixed", value: .array([.string("a"), .number(1)]))) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setAttribute("dates", value: .array([.date(Date())]))) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testEmailAndPhoneHelpersValidateFormats() async throws {
        await XCTAssertThrowsErrorAsync(try await appactor.setEmail("bad-email")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        await XCTAssertThrowsErrorAsync(try await appactor.setPhoneNumber("abc")) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    /// What `AppActor.platformName` reports on the destination these tests are
    /// running against. Hard-coding "macos" made both of the tests below pass
    /// only on `swift test`'s macOS destination and fail the moment they were
    /// run on a simulator -- which is where the SDK actually ships.
    private var expectedPlatform: String {
        #if os(iOS)
        return "ios"
        #elseif os(tvOS)
        return "tvos"
        #elseif os(watchOS)
        return "watchos"
        #elseif os(macOS)
        return "macos"
        #else
        return "apple"
        #endif
    }

    func testAutomaticProfileContextSendsServerRoutedSystemAttributesWithoutIdfv() async throws {
        try await appactor.collectAutomaticProfileContext()

        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertEqual(attributes[AppActorAttributeKey.platform], .string(expectedPlatform))
        XCTAssertNotNil(attributes[AppActorAttributeKey.locale])
        XCTAssertNotNil(attributes[AppActorAttributeKey.timezone])
        XCTAssertNotNil(attributes[AppActorAttributeKey.osVersion])
        XCTAssertNotNil(attributes[AppActorAttributeKey.deviceModel])
        XCTAssertNil(attributes[AppActorAttributeKey.idfv])
        XCTAssertTrue(attributes.keys.allSatisfy { $0.hasPrefix("$") })
    }

    func testAutomaticProfileContextIncludesWrapperPlatformInfo() async throws {
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            options: .init(platformInfo: AppActorPlatformInfo(flavor: "flutter", version: "0.0.9"))
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)

        try await appactor.collectAutomaticProfileContext()

        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes[AppActorAttributeKey.platformFlavor], .string("flutter"))
        XCTAssertEqual(attributes[AppActorAttributeKey.platformVersion], .string("0.0.9"))
    }

    func testAutomaticProfileContextSkipsRedundantWriteWhenUnchanged() async throws {
        try await appactor.collectAutomaticProfileContext()
        let countAfterFirst = client.patchAttributesCalls.count
        XCTAssertGreaterThanOrEqual(countAfterFirst, 1)

        // Second launch with identical device context must not issue another PATCH.
        try await appactor.collectAutomaticProfileContext()
        XCTAssertEqual(client.patchAttributesCalls.count, countAfterFirst)
    }

    func testAutomaticProfileContextResendsWhenDeviceContextChanges() async throws {
        try await appactor.collectAutomaticProfileContext()
        let countAfterFirst = client.patchAttributesCalls.count

        // Reconfigure with different wrapper platform info → device context changes.
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_attributes",
            baseURL: URL(string: "https://api.test.appactor.com")!,
            options: .init(platformInfo: AppActorPlatformInfo(flavor: "flutter", version: "9.9.9"))
        )
        appactor.configureForTesting(config: config, client: client, storage: storage)

        try await appactor.collectAutomaticProfileContext()
        XCTAssertGreaterThan(client.patchAttributesCalls.count, countAfterFirst)
        XCTAssertEqual(
            client.patchAttributesCalls.last?.request.attributes[AppActorAttributeKey.platformVersion],
            .string("9.9.9")
        )
    }

    func testAutomaticProfileContextResendsAfterTransientFailure() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        // First launch fails transiently: flush swallows the error and leaves the bucket
        // queued, so the fingerprint must NOT be persisted as delivered.
        try await appactor.collectAutomaticProfileContext()
        let countAfterFailedLaunch = client.patchAttributesCalls.count

        // Recovery launch must NOT be skipped — it re-attempts and delivers.
        client.patchAttributesHandler = nil
        try await appactor.collectAutomaticProfileContext()
        XCTAssertGreaterThan(client.patchAttributesCalls.count, countAfterFailedLaunch)

        // Now that it delivered, an unchanged launch is correctly skipped.
        let countAfterDelivery = client.patchAttributesCalls.count
        try await appactor.collectAutomaticProfileContext()
        XCTAssertEqual(client.patchAttributesCalls.count, countAfterDelivery)
    }

    func testIDFARequiresExplicitCollectionExistingAuthorizationAndNonzeroUUID() throws {
        for status in [nil, "denied", "not_determined", "restricted", "unknown"] {
            XCTAssertNil(AppActor.authorizedIDFA(optedIn: true, consent: status) {
                XCTFail("Read IDFA before authorization")
                return nil
            })
        }
        XCTAssertNil(AppActor.authorizedIDFA(optedIn: false, consent: "authorized") {
            XCTFail("Automatic collection must not read IDFA")
            return nil
        })
        XCTAssertNil(AppActor.authorizedIDFA(optedIn: true, consent: "authorized") { nil })
        XCTAssertNil(AppActor.authorizedIDFA(optedIn: true, consent: "authorized") {
            UUID(uuidString: "00000000-0000-0000-0000-000000000000")
        })
        let uuid = UUID()
        XCTAssertEqual(AppActor.authorizedIDFA(optedIn: true, consent: "authorized") { uuid }, uuid.uuidString)
        for key in ["$idfa", "$fcmToken"] {
            XCTAssertNoThrow(try AppActorAttributeKey.validateReserved(key))
            XCTAssertThrowsError(try AppActorAttributeKey.validateCustom(key))
        }
    }

    func testConsentAndIDFAChangeFingerprintAndExplicitCollectionIsDeduplicated() async throws {
        let first = AppActor.profileContextFingerprint(["$attConsentStatus": "authorized", "$idfa": "a"])
        XCTAssertNotEqual(first, AppActor.profileContextFingerprint(["$attConsentStatus": "denied", "$idfa": "a"]))
        XCTAssertNotEqual(first, AppActor.profileContextFingerprint(["$attConsentStatus": "authorized", "$idfa": "b"]))
        try await appactor.collectDeviceIdentifiers()
        let count = client.patchAttributesCalls.count
        try await appactor.collectDeviceIdentifiers()
        try await appactor.collectAutomaticProfileContext()
        XCTAssertEqual(client.patchAttributesCalls.count, count)
    }

    func testDynamicTrackingStatusReadsUnsignedGetterAndFailsClosed() {
        XCTAssertNil(TrackingAuthorization.status(of: nil))
        XCTAssertNil(TrackingAuthorization.status(of: NSObject.self))
        XCTAssertEqual(TrackingAuthorization.status(of: AuthorizedTrackingStub.self), "authorized")
        XCTAssertEqual(TrackingAuthorization.status(of: DeniedTrackingStub.self), "denied")
    }

    func testIDFAValuesNeverReachStandardDefaultsOrReplayAfterOfflineAttempt() async throws {
        let key = AppActorPaymentStorageKey.customerAttributesQueue
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }
        defaults.removeObject(forKey: key)
        let manager = AppActorCustomerAttributesManager(
            storage: AppActorUserDefaultsPaymentStorage(), client: client, trackingStatus: { "authorized" }
        )
        let id = UUID().uuidString
        try manager.enqueueAttributes(appUserId: "u", attributes: ["$idfa": .string(id), "tier": "gold"])
        XCTAssertFalse(try XCTUnwrap(defaults.string(forKey: key)).contains(id))
        for alias in ["idfa", "ios_ifa", "IFA"] {
            try manager.enqueueIntegrationIdentifier(appUserId: "u", key: alias, value: id)
            XCTAssertFalse(try XCTUnwrap(defaults.string(forKey: key)).contains(id))
        }
        client.patchIntegrationIdentifiersHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["$idfa"], .string(id))
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers["idfa"], id)
        let persisted = try XCTUnwrap(defaults.string(forKey: key))
        XCTAssertFalse(persisted.contains(id))
        XCTAssertTrue(persisted.contains("idfaKeys"))
        client.patchIntegrationIdentifiersHandler = nil
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.count, 1)
        let revoked = AppActorCustomerAttributesManager(
            storage: AppActorUserDefaultsPaymentStorage(), client: client, trackingStatus: { "denied" }
        )
        try await revoked.flush(appUserId: "u")
        XCTAssertEqual(client.deleteAttributeCalls.map(\.key), ["$idfa"])
        XCTAssertEqual(Set(client.deleteIntegrationIdentifierCalls.map(\.key)), ["idfa", "ios_ifa", "IFA"])
    }

    func testCustomFieldsAndMetadataCannotPersistIDFAOrBypassATT() async throws {
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "denied" })
        let id = UUID().uuidString
        try manager.enqueueAttributes(appUserId: "u", attributes: ["idfa": .string(id), "tier": "gold"])
        try manager.enqueueAttribution(appUserId: "u", attribution: AppActorAttribution(
            provider: "partner", metadata: ["IDFA": .string(id), "ios_ifa": .string(id), "channel": "social"]
        ))
        let persisted = try XCTUnwrap(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        XCTAssertFalse(persisted.contains(id))
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["tier": "gold"])
        XCTAssertEqual(client.patchAttributionCalls.last?.request.attribution.metadata, ["channel": "social"])
    }

    func testSplitRejectedBatchRetriesOnlyOrdinaryFields() async throws {
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
        let id = UUID().uuidString
        try manager.enqueueAttributes(appUserId: "u", attributes: ["$idfa": .string(id), "tier": "gold"])
        client.patchAttributesHandler = { _, request in
            if request.attributes["$idfa"] != nil {
                throw AppActorError.serverError(httpStatus: 422, code: nil, message: nil, details: nil, requestId: nil)
            }
            return AppActorMutationResult(requestId: nil)
        }
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchAttributesCalls.count, 2)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["tier": "gold"])
        XCTAssertNil(manager.pendingBucket(appUserId: "u"))
    }

    func testUpgradeScrubsLegacyIDFAWithoutReplayingOrLosingOtherWrites() async throws {
        let key = AppActorPaymentStorageKey.customerAttributesQueue
        let id = UUID().uuidString
        storage.set("""
        {"buckets":{"u":{"attributes":{"$idfa":"\(id)","tier":"gold"},
        "integrationIdentifiers":{"idfa":"\(id)","gclid":"click"}}}}
        """, forKey: key)
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
        XCTAssertFalse(try XCTUnwrap(storage.string(forKey: key)).contains(id))
        try await manager.flush(appUserId: "u")
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["tier": "gold"])
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers, ["gclid": "click"])
    }

    func testRevocationBetweenReconciliationAndPatchRemovesStaleAuthorization() async throws {
        for includeID in [true, false] {
            let firstRead = AttributeFlushInjectionState()
            let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: {
                firstRead.shouldInject() ? "authorized" : "denied"
            })
            var attributes: [String: AppActorAttributeValue] = ["tier": "gold", "$attConsentStatus": "authorized"]
            if includeID { attributes["$idfa"] = .string(UUID().uuidString) }
            try manager.enqueueAttributes(appUserId: "u", attributes: attributes)
            try await manager.flush(appUserId: "u")
            XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, ["tier": "gold", "$attConsentStatus": "denied"])
            XCTAssertNil(manager.pendingBucket(appUserId: "u"))
        }
        XCTAssertEqual(client.patchAttributesCalls.count, 2)
    }

    func testRetryAfterRevocationDeletesPreviouslySentIDsAndKeepsOtherKeys() async throws {
        let value = UUID().uuidString
        let authorized = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "authorized" })
        try authorized.enqueueAttributes(appUserId: "u", attributes: ["$idfa": .string(value)])
        try authorized.enqueueIntegrationIdentifier(appUserId: "u", key: "idfa", value: value)
        try await authorized.flush(appUserId: "u")
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers, ["idfa": value])
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["$idfa"], .string(value))
        XCTAssertFalse(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue)?.contains(value) == true)

        client.patchIntegrationIdentifiersHandler = { _, _ in throw AppActorError.networkError(URLError(.notConnectedToInternet)) }
        try authorized.enqueueIntegrationIdentifier(appUserId: "u", key: "idfa", value: value)
        try await authorized.flush(appUserId: "u")
        client.patchIntegrationIdentifiersHandler = nil
        let revoked = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "denied" })
        try revoked.enqueueIntegrationIdentifier(appUserId: "u", key: "gclid", value: "keep")
        try await revoked.flush(appUserId: "u")
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers, ["gclid": "keep"])
        XCTAssertEqual(client.deleteAttributeCalls.map(\.key), ["$idfa"])
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.map(\.key), ["idfa"])
        XCTAssertNil(revoked.pendingBucket(appUserId: "u"))
        try await revoked.flush(appUserId: "u")
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.count, 1)
    }

    func testOfflineRevocationPurgesIDsBeforeUnrelatedNetworkFailure() async throws {
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { "restricted" })
        let id = UUID().uuidString
        try manager.enqueueAttributes(appUserId: "u", attributes: ["tier": "free", "$idfa": .string(id)])
        try manager.enqueueIntegrationIdentifier(appUserId: "u", key: "idfa", value: id)
        client.patchAttributesHandler = { _, _ in throw AppActorError.networkError(URLError(.notConnectedToInternet)) }
        try await manager.flush(appUserId: "u")
        let queued = try XCTUnwrap(manager.pendingBucket(appUserId: "u"))
        XCTAssertEqual(queued.attributes, ["tier": "free", "$attConsentStatus": "restricted"])
        XCTAssertTrue(queued.integrationIdentifiers.isEmpty)
        XCTAssertFalse(try XCTUnwrap(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue)).contains(id))
    }

    func testManualIDFAAndAliasesRejectZeroAndMissingConsent() async throws {
        let zero = "00000000-0000-0000-0000-000000000000"
        try await appactor.setIntegrationIdentifier(.idfa, value: zero)
        XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
        for status in ["denied", "authorized", "unknown"] {
            let manager = AppActorCustomerAttributesManager(storage: storage, client: client, trackingStatus: { status })
            for key in ["idfa", "IDFA", "ios_ifa", "ifa", "iosIfa"] {
                let value = status == "authorized" ? zero : UUID().uuidString
                try manager.enqueueIntegrationIdentifier(appUserId: "u", key: key, value: value)
            }
            try await manager.flush(appUserId: "u")
            XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
            XCTAssertNil(manager.pendingBucket(appUserId: "u"))
        }
    }

    func testAttributionSeparatorsAreScalarsAndFieldsStayWithinLimits() throws {
        XCTAssertNil(AttributionURL("app://open#\u{0301}?gclid=x"))
        XCTAssertNil(AttributionURL("app://open?utm_term=%E2%80%8B&utm_medium=%EF%BB%BF"))
        let link = try XCTUnwrap(AttributionURL("app://open?\u{0301}&gclid=g#\u{0301}&ttclid=t"))
        XCTAssertEqual(link.identifiers, ["gclid": "g"])
        XCTAssertEqual(AttributionURL("app://o?wbraid=w&gbraid=b&gclid=g")?.attribution.clickId, "g")
        let meta = try XCTUnwrap(AttributionURL("app://o?fbclid=f&utm_campaign=yaz_kampanyası+🔥"))
        XCTAssertEqual(meta.attribution.clickId, "f")
        XCTAssertEqual(meta.attribution.campaign, "yaz_kampanyası 🔥")
        XCTAssertEqual(meta.attribution.metadata, ["fbclid": "f"])
        XCTAssertEqual(AttributionURL("app://o?fbclid=f", timestampMs: 123)?.identifiers, ["fbc": "fb.1.123.f"])
        for (key, limit) in [("utm_source", 64), ("utm_id", 120), ("gclid", 255)] {
            let url = "app://o?\(key)=" + String(repeating: "x", count: limit)
            XCTAssertNotNil(AttributionURL(url))
            XCTAssertNil(AttributionURL(url + "x"))
        }
        let url = "app://o?gclid=g#".padding(toLength: 8192, withPad: "x", startingAt: 0)
        XCTAssertNotNil(AttributionURL(url))
        XCTAssertNil(AttributionURL(url + "x"))
    }

    func testRetryStripsStaleAdvertisingIDWithoutAuthorization() async throws {
        guard AppActor.attConsentStatus != "authorized" else { throw XCTSkip("Device has tracking permission") }
        let user = appactor.customerAttributesManager.ensureAppUserId()
        try appactor.customerAttributesManager.enqueueAttributes(
            appUserId: user, attributes: ["$idfa": "old", "$attConsentStatus": "authorized", "tier": "free"]
        )
        try await appactor.customerAttributesManager.flush(appUserId: user)
        var expected: [String: AppActorAttributeValue] = ["tier": "free"]
        if let status = AppActor.attConsentStatus, ["denied", "restricted"].contains(status) {
            expected["$attConsentStatus"] = .string(status)
        }
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes, expected)
    }

    func testDeepLinkWritesOnlyAllowedIDsAndAttribution() async throws {
        try await appactor.collectAttributionFromUrl("app://open?ttclid=&gclid=%0A&fbclid=%ZZ&gbraid=" +
            String(repeating: "x", count: 256) + "#?gclid=x")
        XCTAssertTrue(client.patchAttributionCalls.isEmpty)
        XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
        try await appactor.collectAttributionFromUrl("app://open?ttclid=t&gclid=g&gclid=later&gbraid=b&wbraid=w&fbclid=f" +
            "&utm_source=shop&utm_medium=cpc&utm_campaign=Big+Sale&utm_term=caf%C3%A9&utm_content=ad&utm_id=42&ip=ignored")
        let request = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
        XCTAssertEqual(request.provider, "deep_link")
        XCTAssertEqual(request.source, "shop")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(json["network"] as? String, "shop")
        XCTAssertEqual(json["provider_name"] as? String, "shop")
        XCTAssertEqual(json["provider"] as? String, "deep_link")
        XCTAssertEqual(request.medium, "cpc")
        XCTAssertEqual(request.campaign, "Big Sale")
        XCTAssertEqual(request.keyword, "café")
        XCTAssertEqual(request.creative, "ad")
        XCTAssertEqual(request.campaignId, "42")
        XCTAssertEqual(request.clickId, "t")
        XCTAssertEqual(request.metadata, ["fbclid": "f"])
        var ids = try XCTUnwrap(client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers)
        XCTAssertNotNil(ids.removeValue(forKey: "fbc")?.range(of: #"^fb\.1\.\d{13}\.f$"#, options: .regularExpression))
        XCTAssertEqual(ids, ["ttclid": "t", "gclid": "g", "gbraid": "b", "wbraid": "w"])
    }

    func testCollectDeviceIdentifiersUsesProfileCurrentSystemRoute() async throws {
        try await appactor.collectDeviceIdentifiers()

        let attributes = try XCTUnwrap(client.patchAttributesCalls.last?.request.attributes)
        XCTAssertEqual(attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertEqual(attributes[AppActorAttributeKey.platform], .string(expectedPlatform))
        XCTAssertNotNil(attributes[AppActorAttributeKey.locale])
        XCTAssertNotNil(attributes[AppActorAttributeKey.timezone])
        XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
        XCTAssertTrue(client.patchAttributionCalls.isEmpty)
    }

    func testQueueCoalescesTransientFailuresAndFlushesLatestValues() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setAttribute("plan", value: "free")
        try await appactor.setAttribute("plan", value: "pro")
        try await appactor.unsetAttribute("legacy")

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        var pending = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId))
        XCTAssertEqual(pending.attributes["plan"], .string("pro"))
        XCTAssertEqual(pending.unsetAttributeKeys, ["legacy"])

        client.patchAttributesHandler = nil
        try await appactor.flushPendingCustomerAttributeWritesForCurrentUser()

        pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["plan"], .string("pro"))
        XCTAssertEqual(client.deleteAttributeCalls.last?.key, "legacy")
    }

    func testOneBadKeyAmongManyIsIsolatedByHalving() async throws {
        let conflict = AppActorError.serverError(httpStatus: 409, code: "CONFLICT", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, request in
            if request.attributes["key_13"] != nil { throw conflict }
            return AppActorMutationResult(requestId: nil)
        }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        var attributes: [String: AppActorAttributeValue] = [:]
        for index in 0..<32 { attributes["key_\(index)"] = .number(Double(index)) }
        try manager.enqueueAttributes(appUserId: "user_1", attributes: attributes)
        try manager.enqueueAttribution(appUserId: "user_1", attribution: AppActorAttribution(network: "meta"))

        try await manager.flush(appUserId: "user_1")

        // Only key_13 is dropped, and the attribution queued behind the batch still goes out.
        XCTAssertNil(manager.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(rejectingClient.patchAttributesCalls.count, 11)
        XCTAssertEqual(rejectingClient.patchAttributionCalls.last?.request.attribution.network, "meta")
        let delivered = rejectingClient.patchAttributesCalls
            .filter { $0.request.attributes["key_13"] == nil }
            .flatMap { $0.request.attributes.keys }
        XCTAssertEqual(Set(delivered), Set(attributes.keys).subtracting(["key_13"]))
    }

    func testProtectedDeleteOnlyUnblocksOnVerifiedPermanentRejection() async throws {
        let manager = AppActorCustomerAttributesManager(storage: storage, client: client)
        try manager.enqueueAttributes(appUserId: "u", attributes: [:], unsetKeys: ["$idfa"])
        try manager.enqueueIntegrationIdentifier(appUserId: "u", key: "firebase_app_instance_id", value: "fid")
        try manager.enqueueAttribution(appUserId: "u", attribution: AppActorAttribution(network: "meta"))
        for (status, verified) in [(400, false), (404, false), (408, true), (429, true), (503, true), (0, false)] {
            client.deleteAttributeHandler = { _, _ in
                if status == 0 { throw AppActorError.networkError(URLError(.timedOut)) }
                throw AppActorError.serverError(httpStatus: status, code: nil, message: nil, details: nil,
                                               requestId: nil, isSignatureVerified: verified)
            }
            _ = try? await manager.flush(appUserId: "u")
            XCTAssertEqual(manager.pendingBucket(appUserId: "u")?.unsetAttributeKeys, ["$idfa"])
            XCTAssertTrue(client.patchIntegrationIdentifiersCalls.isEmpty)
            XCTAssertTrue(client.patchAttributionCalls.isEmpty)
        }
        client.deleteAttributeHandler = { _, _ in
            throw AppActorError.serverError(httpStatus: 422, code: nil, message: nil, details: nil,
                                           requestId: nil, isSignatureVerified: true)
        }
        try await manager.flush(appUserId: "u")
        XCTAssertNil(manager.pendingBucket(appUserId: "u"))
        XCTAssertEqual(client.patchIntegrationIdentifiersCalls.count, 1)
        XCTAssertEqual(client.patchAttributionCalls.count, 1)
    }

    func testUnsetForAUserTheServerDoesNotHaveIsDone() async throws {
        let notFound = AppActorError.serverError(httpStatus: 404, code: "NOT_FOUND", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.deleteAttributeHandler = { _, _ in throw notFound }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: [:], unsetKeys: ["plan"])
        try manager.enqueueIntegrationIdentifier(appUserId: "user_1", key: "firebase_app_instance_id", value: "fid")

        try await manager.flush(appUserId: "user_1")

        XCTAssertNil(manager.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(rejectingClient.patchIntegrationIdentifiersCalls.count, 1)
    }

    func testAttributeWriteBeforeFirstUnlockDoesNotMintAnIdentity() async throws {
        let isAvailable = AppActorProtectedData.isAvailable
        defer { AppActorProtectedData.isAvailable = isAvailable }
        // Before the first unlock the stored identity reads as missing.
        storage.remove(forKey: AppActorPaymentStorageKey.appUserId)
        AppActorProtectedData.isAvailable = { false }

        do {
            try await appactor.setAttribute("plan", value: "pro")
            XCTFail("The write should be refused while protected data is unavailable")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .notAvailable)
        }
        XCTAssertNil(storage.currentAppUserId)

        AppActorProtectedData.isAvailable = { true }
        try await appactor.setAttribute("plan", value: "pro")
        XCTAssertNotNil(storage.currentAppUserId)
    }

    func testPermanentRejectionDropsQueuedAttributionWhileTransientErrorKeepsItQueued() async throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: client)

        // Transient network failure keeps the attribution queued.
        client.patchAttributionHandler = { _, _ in throw AppActorError.networkError(URLError(.notConnectedToInternet)) }
        let queued = AppActorAttribution(network: "meta", campaign: "spring")
        try manager.enqueueAttribution(appUserId: "user_1", attribution: queued)
        try await manager.flush(appUserId: "user_1")
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_1")?.attribution, queued)

        // Unsigned 400 from a proxy/captive portal also stays queued.
        client.patchAttributionHandler = { _, _ in
            throw AppActorError.serverError(
                httpStatus: 400,
                code: "PROXY_BAD_REQUEST",
                message: nil,
                details: nil,
                requestId: nil,
                isSignatureVerified: false
            )
        }
        try await manager.flush(appUserId: "user_1")
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_1")?.attribution, queued)

        // Signed permanent rejections (400, 409, 413, 422) drop bucket.attribution = nil.
        for status in [400, 409, 413, 422] {
            let permanentError = AppActorError.serverError(
                httpStatus: status,
                code: "REJECTED_\(status)",
                message: nil,
                details: nil,
                requestId: nil
            )
            client.patchAttributionHandler = { _, _ in throw permanentError }
            try manager.enqueueAttribution(appUserId: "user_1", attribution: AppActorAttribution(network: "bad_\(status)"))
            try await manager.flush(appUserId: "user_1")
            XCTAssertNil(manager.pendingBucket(appUserId: "user_1")?.attribution, "HTTP \(status) should drop queued attribution")
        }

        // Subsequent valid attribution delivers cleanly.
        client.patchAttributionHandler = nil
        let valid = AppActorAttribution(network: "apple_search_ads", campaign: "recovered")
        try manager.enqueueAttribution(appUserId: "user_1", attribution: valid)
        try await manager.flush(appUserId: "user_1")
        XCTAssertNil(manager.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(client.patchAttributionCalls.last?.request.attribution, valid)
    }

    func testLegacy024QueueJSONWithRemovedAttributionSnapshotKeysDecodesCleanly() async throws {
        let queueStorage = InMemoryPaymentStorage()
        let legacyWithPendingJSON = """
        {
          "buckets": {
            "user_1": {
              "attributes": { "plan": "pro" },
              "unsetAttributeKeys": ["old_key"],
              "integrationIdentifiers": { "appsflyer_id": "af_1" },
              "unsetIntegrationIdentifierKeys": [],
              "attribution": { "provider": "custom", "network": "facebook", "campaign": "launch" },
              "updatedAt": 1700000000
            }
          },
          "customAttributionSnapshots": {
            "user_1": { "provider": "custom", "network": "facebook", "campaign": "launch" }
          },
          "deliveredAttributions": {
            "user_1": { "provider": "custom", "network": "facebook" }
          }
        }
        """
        queueStorage.set(legacyWithPendingJSON, forKey: AppActorPaymentStorageKey.customerAttributesQueue)

        let reloaded = AppActorCustomerAttributesManager(storage: queueStorage, client: client)
        let pending = try XCTUnwrap(reloaded.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(pending.attributes["plan"], .string("pro"))
        XCTAssertEqual(pending.unsetAttributeKeys, ["old_key"])
        XCTAssertEqual(pending.integrationIdentifiers["appsflyer_id"], "af_1")
        XCTAssertEqual(pending.attribution?.network, "facebook")
        XCTAssertEqual(pending.attribution?.campaign, "launch")

        try await reloaded.flush(appUserId: "user_1")
        XCTAssertNil(reloaded.pendingBucket(appUserId: "user_1"))
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["plan"], .string("pro"))
        XCTAssertEqual(client.patchAttributionCalls.last?.request.attribution.campaign, "launch")

        // Empty buckets with leftover 0.2.4 snapshot keys must be treated as empty.
        let legacyEmptyBucketsJSON = """
        {
          "buckets": {},
          "customAttributionSnapshots": {
            "user_2": { "provider": "custom", "network": "facebook" }
          },
          "deliveredAttributions": {
            "user_2": { "provider": "custom", "network": "facebook" }
          }
        }
        """
        queueStorage.set(legacyEmptyBucketsJSON, forKey: AppActorPaymentStorageKey.customerAttributesQueue)
        let emptyManager = AppActorCustomerAttributesManager(storage: queueStorage, client: client)
        XCTAssertTrue(emptyManager.pendingUserIds().isEmpty)
        XCTAssertNil(emptyManager.pendingBucket(appUserId: "user_2"))
    }

    func testAuthFailureKeepsTheQueue() async throws {
        let unauthorized = AppActorError.serverError(httpStatus: 401, code: "UNAUTHORIZED", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, _ in throw unauthorized }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: ["plan": .string("pro")])

        do {
            try await manager.flush(appUserId: "user_1")
            XCTFail("A 401 should be thrown")
        } catch let error as AppActorError {
            XCTAssertEqual(error.httpStatus, 401)
        }

        XCTAssertEqual(manager.pendingBucket(appUserId: "user_1")?.attributes["plan"], .string("pro"))
    }

    func testOfflineQueuePreservesDateBoolAndListAttributeValues() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setAttributes([
            "created_at": .date(createdAt),
            "subscriber": .bool(true),
            "tags": .array([.string("ios"), .string("pro")]),
        ])

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        var pending = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId))
        XCTAssertEqual(pending.attributes["created_at"], .date(createdAt))
        XCTAssertEqual(pending.attributes["subscriber"], .bool(true))
        XCTAssertEqual(pending.attributes["tags"], .array([.string("ios"), .string("pro")]))

        client.patchAttributesHandler = nil
        try await appactor.flushPendingCustomerAttributeWritesForCurrentUser()

        pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["created_at"], .date(createdAt))
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["subscriber"], .bool(true))
        XCTAssertEqual(client.patchAttributesCalls.last?.request.attributes["tags"], .array([.string("ios"), .string("pro")]))
    }

    func testFlushPreservesConcurrentAttributeMutationForSameKey() async throws {
        let manager = appactor.customerAttributesManager
        let injectionState = AttributeFlushInjectionState()
        client.patchAttributesHandler = { appUserId, request in
            guard
                injectionState.shouldInject(),
                request.attributes["plan"] == .string("free")
            else {
                return AppActorMutationResult(requestId: "req_mock_attributes")
            }

            try manager.enqueueAttributes(
                appUserId: appUserId,
                attributes: ["plan": .string("pro")]
            )
            return AppActorMutationResult(requestId: "req_mock_attributes")
        }

        try await appactor.setAttribute("plan", value: "free")

        XCTAssertEqual(client.patchAttributesCalls.count, 2)
        XCTAssertEqual(client.patchAttributesCalls[0].request.attributes["plan"], .string("free"))
        XCTAssertEqual(client.patchAttributesCalls[1].request.attributes["plan"], .string("pro"))

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        let pending = appactor.customerAttributesManager.pendingBucket(appUserId: appUserId) ?? .init()
        XCTAssertTrue(pending.isEmpty)
    }

    func testQueuedAnonymousAttributesFlushBeforeLoginWithOldIdentity() async throws {
        storage.setAppUserId("anon_user")
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }

        try await appactor.setEmail("anon@example.com")

        client.patchAttributesHandler = nil
        client.loginHandler = { request in
            XCTAssertEqual(request.currentAppUserId, "anon_user")
            return AppActorLoginResult(
                appUserId: "identified_user",
                customerInfo: AppActorCustomerInfo(appUserId: "identified_user"),
                customerETag: nil,
                requestId: "req_login",
                signatureVerified: false
            )
        }

        _ = try await appactor.logIn(newAppUserId: "identified_user")

        _ = try await waitForPatchAttributesCall(appUserId: "identified_user") { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(storage.currentAppUserId, "identified_user")
        XCTAssertEqual(client.patchAttributesCalls.map(\.appUserId), ["anon_user", "anon_user", "identified_user"])
        XCTAssertFalse(client.patchAttributesCalls.contains { call in
            call.appUserId == "identified_user" && call.request.attributes[AppActorAttributeKey.email] != nil
        })
    }

    func testLogInRefreshesAutomaticProfileContextForNewIdentity() async throws {
        storage.setAppUserId("anon_user")

        _ = try await appactor.logIn(newAppUserId: "identified_user")

        let call = try await waitForPatchAttributesCall(appUserId: "identified_user") { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(call.appUserId, "identified_user")
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.platform])
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.locale])
    }

    func testLogOutRefreshesAutomaticProfileContextForNewAnonymousIdentity() async throws {
        storage.setAppUserId("identified_user")

        try await appactor.logOut()

        let newAppUserId = try XCTUnwrap(storage.currentAppUserId)
        XCTAssertTrue(newAppUserId.hasPrefix("appactor-anon-"))
        let call = try await waitForPatchAttributesCall(appUserId: newAppUserId) { attributes in
            attributes[AppActorAttributeKey.sdkVersion] == .string(AppActorSDK.version)
        }
        XCTAssertEqual(call.appUserId, newAppUserId)
        XCTAssertEqual(call.request.attributes[AppActorAttributeKey.sdkVersion], .string(AppActorSDK.version))
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.platform])
        XCTAssertNotNil(call.request.attributes[AppActorAttributeKey.locale])
    }

    func testIntegrationIdentifierAndAttributionUseSeparateQueues() async throws {
        try await appactor.setIntegrationIdentifier("firebase_app_instance_id", value: "fid_123")
        try await appactor.updateAttribution(
            network: "apple_search_ads",
            campaign: "Launch",
            metadata: ["source_detail": "exact"]
        )

        XCTAssertEqual(
            client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers["firebase_app_instance_id"],
            "fid_123"
        )
        XCTAssertEqual(client.patchAttributionCalls.last?.request.attribution.network, "apple_search_ads")
        XCTAssertEqual(client.patchAttributionCalls.last?.request.attribution.metadata["source_detail"], .string("exact"))
    }

    func testNilIntegrationIdentifierClearsExistingIdentifier() async throws {
        try await appactor.setIntegrationIdentifier("firebase_app_instance_id", value: "fid_123")
        try await appactor.setIntegrationIdentifier("firebase_app_instance_id", value: nil)

        XCTAssertEqual(
            client.patchIntegrationIdentifiersCalls.last?.request.integrationIdentifiers["firebase_app_instance_id"],
            "fid_123"
        )
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.map(\.key), ["firebase_app_instance_id"])
    }

	func testIntegrationIdentifierFlushBatchesToBackendRequestLimit() async throws {
		let manager = AppActorCustomerAttributesManager(storage: storage, client: client)
		for index in 0..<26 {
			try manager.enqueueIntegrationIdentifier(
				appUserId: "user_a",
				key: "provider_\(index)",
				value: "value-\(index)"
			)
		}

		try await manager.flush(appUserId: "user_a")

		let batchSizes = client.patchIntegrationIdentifiersCalls.map { $0.request.integrationIdentifiers.count }.sorted()
		XCTAssertEqual(batchSizes, [1, 25])
		XCTAssertNil(manager.pendingBucket(appUserId: "user_a"))
	}

    func testIntegrationIdentifierEnumStringNilClearAndUnset() async throws {
        try await AppActor.shared.setIntegrationIdentifier(.appsflyerId, value: "af_123")
        try await AppActor.shared.setIntegrationIdentifier(.adjustId, value: "adj_123")
        try await AppActor.shared.setIntegrationIdentifier(.branchId, value: "br_123")
        try await AppActor.shared.setIntegrationIdentifier(.firebaseAppInstanceId, value: "fid_123")
        try await AppActor.shared.setIntegrationIdentifier(.oneSignalId, value: "os_123")
        try await AppActor.shared.setIntegrationIdentifier("custom_mmp", value: "cm_123")

        XCTAssertEqual(
            client.patchIntegrationIdentifiersCalls.map { $0.request.integrationIdentifiers },
            [
                ["appsflyer_id": "af_123"],
                ["adjust_adid": "adj_123"],
                ["branch_id": "br_123"],
                ["firebase_app_instance_id": "fid_123"],
                ["onesignal_id": "os_123"],
                ["custom_mmp": "cm_123"],
            ]
        )

        // Nil or whitespace-only values route to unsetIntegrationIdentifier; explicit unset works for both enum & string.
        try await AppActor.shared.setIntegrationIdentifier(.appsflyerId, value: nil)
        try await AppActor.shared.setIntegrationIdentifier("custom_mmp", value: "   ")
        try await AppActor.shared.unsetIntegrationIdentifier(.adjustId)
        try await AppActor.shared.unsetIntegrationIdentifier("branch_id")

        XCTAssertEqual(
            client.deleteIntegrationIdentifierCalls.map(\.key),
            ["appsflyer_id", "custom_mmp", "adjust_adid", "branch_id"]
        )

        await XCTAssertThrowsErrorAsync(
            try await AppActor.shared.setIntegrationIdentifier(.appsflyerId, value: " af_padded")
        ) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testProviderNameIsNeverAnImplicitSourceAfterEncodingAndQueueReload() async throws {
        let name = String(repeating: "x", count: 65)
        let attribution = AppActorAttribution(provider: "custom", providerName: name)
        XCTAssertNil(attribution.source)
        let decoded = try JSONDecoder().decode(AppActorAttribution.self, from: JSONEncoder().encode(attribution))
        XCTAssertNil(decoded.source)
        try await appactor.updateAttribution(decoded)
        let sent = try XCTUnwrap(client.patchAttributionCalls.first?.request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(sent)) as? [String: Any])
        let payload = try XCTUnwrap(json["attribution"] as? [String: Any])
        XCTAssertEqual(payload["provider_name"] as? String, name)
        XCTAssertNil(payload["source"])
        XCTAssertEqual(payload["network"] as? String, "custom")
    }

    func testAttributionBodyLimitIncludesAliasesAddedOnQueueReload() async throws {
        var value = AppActorAttribution(provider: "custom")
        value.campaignName = String(repeating: "x", count: 255)
        for index in 0..<16 { value.metadata["k\(index)"] = .string(String(repeating: "x", count: 990)) }
        await XCTAssertThrowsErrorAsync(try await appactor.updateAttribution(value)) { error in
            XCTAssertTrue(String(describing: error).contains("16384"))
        }
        XCTAssertTrue(client.patchAttributionCalls.isEmpty)
        value.metadata["k15"] = nil
        try await appactor.updateAttribution(value)
        XCTAssertEqual(client.patchAttributionCalls.first?.request.attribution.campaign, value.campaignName)
    }

    func testAttributionFieldLimitsUseServerUTF16Counts() async throws {
        let fields: [(WritableKeyPath<AppActorAttribution, String?>, Int)] = [
            (\.source, 64), (\.status, 64), (\.providerName, 120), (\.network, 120),
            (\.campaignId, 120), (\.adGroupId, 120), (\.adId, 120), (\.creativeId, 120), (\.keywordId, 120),
            (\.campaignName, 255), (\.adGroupName, 255), (\.adName, 255), (\.creativeName, 255),
            (\.campaign, 255), (\.adGroup, 255), (\.ad, 255), (\.keyword, 255), (\.creative, 255), (\.clickId, 255),
            (\.medium, 512)
        ]
        for (field, limit) in fields {
            var value = AppActorAttribution(provider: "custom")
            value.source = "explicit"
            value[keyPath: field] = String(repeating: "ü", count: limit - 2) + "🦊"
            try await appactor.updateAttribution(value)
            value[keyPath: field]! += "x"
            await XCTAssertThrowsErrorAsync(try await appactor.updateAttribution(value)) { error in
                XCTAssertEqual((error as? AppActorError)?.kind, .validation)
            }
        }
        XCTAssertEqual(client.patchAttributionCalls.count, fields.count)
        var fallback = AppActorAttribution(provider: "short")
        fallback.network = String(repeating: "x", count: 65)
        await XCTAssertThrowsErrorAsync(try await appactor.updateAttribution(fallback)) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
    }

    func testExplicitCollectionCannotFollowLoginOrRoundTripToOriginalIdentity() async throws {
        let sdk = try XCTUnwrap(appactor)
        let original = sdk.paymentContext.storefrontCountryProvider
        defer { sdk.paymentContext.storefrontCountryProvider = original }
        for roundTrip in [false, true] {
            storage.setAppUserId("account-a")
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (paused, resume) = AsyncStream<Void>.makeStream()
            sdk.paymentContext.storefrontCountryProvider = {
                signal.finish()
                for await _ in paused {}
                return "ZZ"
            }
            let collection = Task { try await sdk.collectDeviceIdentifiers() }
            for await _ in started {}
            sdk.paymentContext.storefrontCountryProvider = { "TR" }
            do {
                _ = try await sdk.logIn(newAppUserId: "account-b")
                if roundTrip { _ = try await sdk.logIn(newAppUserId: "account-a") }
                await sdk.paymentContext.profileContextSyncTask?.value
            } catch {
                resume.finish()
                throw error
            }
            let count = client.patchAttributesCalls.count
            resume.finish()
            try await collection.value
            XCTAssertEqual(storage.currentAppUserId, roundTrip ? "account-a" : "account-b")
            XCTAssertEqual(client.patchAttributesCalls.count, count)
            XCTAssertFalse(client.patchAttributesCalls.contains {
                $0.request.attributes[AppActorAttributeKey.storefrontCountry] == .string("ZZ")
            })
            for user in ["account-a", "account-b"] {
                XCTAssertNil(sdk.paymentStorage?.string(forKey: AppActorPaymentStorageKey.deviceIdentifiersFingerprintPrefix + user))
                XCTAssertNil(sdk.customerAttributesManager.pendingBucket(appUserId: user))
            }
        }
    }

    func testUpdateAttributionStructAndConvenienceOverloads() async throws {
        let structured = AppActorAttribution(
            provider: "custom",
            providerName: "meta",
            campaignId: "cmp_1",
            campaignName: "Spring",
            metadata: ["channel": .string("paid")]
        )
        try await AppActor.shared.updateAttribution(structured)

        try await AppActor.shared.updateAttribution(
            network: "tiktok",
            source: "tiktok_ads",
            medium: "cpc",
            campaign: "launch",
            adGroup: "broad",
            ad: "video_1",
            keyword: "watch faces",
            creative: "clip_a",
            clickId: "clk_9",
            metadata: ["tier": .string("t1")]
        )

        XCTAssertEqual(client.patchAttributionCalls.count, 2)
        XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.provider, "custom")
        XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.providerName, "meta")
        XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.campaignId, "cmp_1")
        XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.campaignName, "Spring")
        XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.metadata["channel"], .string("paid"))

        let second = client.patchAttributionCalls[1].request.attribution
        XCTAssertEqual(second.provider, "tiktok")
        XCTAssertEqual(second.network, "tiktok")
        XCTAssertEqual(second.source, "tiktok_ads")
        XCTAssertEqual(second.medium, "cpc")
        XCTAssertEqual(second.campaign, "launch")
        XCTAssertEqual(second.adGroup, "broad")
        XCTAssertEqual(second.ad, "video_1")
        XCTAssertEqual(second.keyword, "watch faces")
        XCTAssertEqual(second.creative, "clip_a")
        XCTAssertEqual(second.clickId, "clk_9")
        XCTAssertEqual(second.metadata["tier"], .string("t1"))

        await XCTAssertThrowsErrorAsync(
            try await AppActor.shared.updateAttribution(network: "facebook", campaign: " spring_sale")
        ) { error in
            XCTAssertEqual((error as? AppActorError)?.kind, .validation)
        }
        XCTAssertEqual(client.patchAttributionCalls.count, 2)
    }

    func testUpdateAttributionQueuesOfflinePersistsAcrossRelaunchAndCoalescesLatest() async throws {
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributionHandler = { _, _ in throw offline }

        try await AppActor.shared.updateAttribution(network: "facebook", campaign: "first")
        try await AppActor.shared.updateAttribution(
            network: "apple_search_ads",
            source: "search",
            campaign: "second",
            metadata: ["exact": .bool(true)]
        )

        let appUserId = try XCTUnwrap(storage.currentAppUserId)
        let queued = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId)?.attribution)
        XCTAssertEqual(queued.network, "apple_search_ads")
        XCTAssertEqual(queued.campaign, "second")

        client.patchAttributionHandler = nil
        let relaunchedManager = AppActorCustomerAttributesManager(storage: try XCTUnwrap(appactor.paymentStorage), client: client)
        try await relaunchedManager.flush(appUserId: appUserId)

        XCTAssertNil(relaunchedManager.pendingBucket(appUserId: appUserId))
        let delivered = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
        XCTAssertEqual(delivered.network, "apple_search_ads")
        XCTAssertEqual(delivered.source, "search")
        XCTAssertEqual(delivered.campaign, "second")
        XCTAssertEqual(delivered.metadata["exact"], .bool(true))
    }

    func testProfileHelpersSetAndClearReservedAttributes() async throws {
        try await AppActor.shared.setDisplayName("Ada Lovelace")
        try await AppActor.shared.setPhoneNumber("+1 555 123 4567")
        try await AppActor.shared.setPushToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))

        let sent = client.patchAttributesCalls.map(\.request.attributes)
        XCTAssertEqual(sent[0][AppActorAttributeKey.displayName], .string("Ada Lovelace"))
        XCTAssertEqual(sent[1][AppActorAttributeKey.phoneNumber], .string("+1 555 123 4567"))
        XCTAssertEqual(sent[2][AppActorAttributeKey.apnsToken], .string("deadbeef"))

        try await AppActor.shared.setEmail(nil)
        try await AppActor.shared.setDisplayName(nil)
        try await AppActor.shared.setPhoneNumber(nil)
        try await AppActor.shared.setPushToken(nil)

        XCTAssertEqual(
            client.deleteAttributeCalls.map(\.key),
            [
                AppActorAttributeKey.email,
                AppActorAttributeKey.displayName,
                AppActorAttributeKey.phoneNumber,
                AppActorAttributeKey.apnsToken,
            ]
        )
    }

	func testAllUserAttributeFlushDrainsPreviousIdentityQueue() async throws {
		storage.setAppUserId("old_user")
		let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
		client.patchAttributesHandler = { _, _ in throw offline }

		try await appactor.setEmail("old@example.com")

		client.loginHandler = { request in
			AppActorLoginResult(
				appUserId: request.newAppUserId,
				customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
				customerETag: "login_etag",
				requestId: "req_login",
				signatureVerified: false
			)
		}

		let info = try await appactor.logIn(newAppUserId: "identified_user")
		XCTAssertEqual(info.appUserId, "identified_user")
		XCTAssertNotNil(appactor.customerAttributesManager.pendingBucket(appUserId: "old_user"))

		client.patchAttributesHandler = nil
		try await appactor.flushPendingCustomerAttributeWritesForAllUsers()

		XCTAssertNil(appactor.customerAttributesManager.pendingBucket(appUserId: "old_user"))
		XCTAssertTrue(client.patchAttributesCalls.contains { call in
			call.appUserId == "old_user" && call.request.attributes[AppActorAttributeKey.email] == .string("old@example.com")
		})
	}

	func testIdentityTransitionsDoNotFailWhenAttributeFlushFails() async throws {
		storage.setAppUserId("old_user")
		try appactor.customerAttributesManager.enqueueAttributes(
			appUserId: "old_user",
			attributes: ["bad_server_value": .string("still_queued")]
		)
		client.patchAttributesHandler = { _, _ in
			throw AppActorError.validationError("server rejected attribute")
		}
		client.loginHandler = { request in
			AppActorLoginResult(
				appUserId: request.newAppUserId,
				customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId),
				customerETag: "login_etag",
				requestId: "req_login",
				signatureVerified: false
			)
		}

		let info = try await appactor.logIn(newAppUserId: "identified_user")

		XCTAssertEqual(info.appUserId, "identified_user")
		XCTAssertEqual(client.loginCalls.count, 1)
		XCTAssertEqual(
			appactor.customerAttributesManager.pendingBucket(appUserId: "old_user")?.attributes["bad_server_value"],
			.string("still_queued")
		)
	}

		func testAttributionCanonicalFieldsValidateBeforeSending() async throws {
            await XCTAssertThrowsErrorAsync(
                try await appactor.updateAttribution(AppActorAttribution())
            ) { error in
                XCTAssertTrue(String(describing: error).contains("provider"))
            }

			await XCTAssertThrowsErrorAsync(
				try await appactor.updateAttribution(AppActorAttribution(
					provider: "custom",
				providerName: " facebook"
			))
		) { error in
			XCTAssertTrue(String(describing: error).contains("provider_name"))
		}

		await XCTAssertThrowsErrorAsync(
			try await appactor.updateAttribution(AppActorAttribution(
				provider: String(repeating: "x", count: 65),
				campaignName: "spring"
			))
		) { error in
			XCTAssertTrue(String(describing: error).contains("provider"))
		}

		await XCTAssertThrowsErrorAsync(
			try await appactor.updateAttribution(AppActorAttribution(
				provider: "custom",
				campaignName: String(repeating: "x", count: 1_025)
			))
		) { error in
			XCTAssertTrue(String(describing: error).contains("campaign_name"))
		}
		XCTAssertTrue(client.patchAttributionCalls.isEmpty)
	}
}

private final class AttributeFlushInjectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var didInject = false

    func shouldInject() -> Bool {
        lock.withLock {
            guard !didInject else { return false }
            didInject = true
            return true
        }
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> Void,
    _ handler: (Error) -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
        handler(error)
    }
}

// MARK: - I-S5-4: An anonymous user's queued writes move with its logIn

extension CustomerAttributesTests {
    func testQueuedMutationsMoveToTheUserTheAnonymousOneWasFoldedInto() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        try manager.enqueueAttributes(appUserId: "user_b", attributes: ["plan": .string("old"), "kept": .string("b")])
        try manager.enqueueAttributes(appUserId: "anon_a", attributes: ["plan": .string("anon")], unsetKeys: ["kept"])
        try manager.enqueueIntegrationIdentifier(appUserId: "anon_a", key: "$onesignalId", value: "os_1")

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(manager.pendingBucket(appUserId: "anon_a"))
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "user_b"))
        XCTAssertEqual(bucket.attributes, ["plan": .string("anon")])
        XCTAssertEqual(bucket.unsetAttributeKeys, ["kept"])
        XCTAssertEqual(bucket.integrationIdentifiers, ["$onesignalId": "os_1"])

        try manager.enqueueAttributes(appUserId: "user_b", attributes: ["plan": .string("new")])
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_b")?.attributes["plan"], .string("new"))
    }

    func testFoldedUsersAttributionReplacesTargetsOlderQueuedAttribution() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        let winter = AppActorAttribution(provider: "custom", campaignName: "winter")
        try manager.enqueueAttribution(appUserId: "user_b", attribution: winter)

        let summer = AppActorAttribution(provider: "custom", campaignName: "summer")
        try manager.enqueueAttribution(appUserId: "anon_a", attribution: summer)

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(manager.pendingBucket(appUserId: "anon_a"))
        XCTAssertEqual(manager.pendingBucket(appUserId: "user_b")?.attribution, summer)
    }

    func testMoveQueuedMutationsWithoutAttributionPreservesTargetsQueuedAttribution() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        let winter = AppActorAttribution(provider: "custom", campaignName: "winter")
        try manager.enqueueAttribution(appUserId: "user_b", attribution: winter)
        try manager.enqueueAttributes(appUserId: "anon_a", attributes: ["plan": .string("pro")])

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(manager.pendingBucket(appUserId: "anon_a"))
        let bucket = try XCTUnwrap(manager.pendingBucket(appUserId: "user_b"))
        XCTAssertEqual(bucket.attributes["plan"], .string("pro"))
        XCTAssertEqual(bucket.attribution, winter)
    }

    func testDeliveredAnonymousAttributionClearsTargetsStaleQueuedAttributionOnLogIn() async throws {
        storage.setAppUserId("user_b")
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }
        client.patchAttributionHandler = { _, _ in throw offline }

        try await AppActor.shared.updateAttribution(network: "winter_net", campaign: "winter")
        try await appactor.logOut()
        await appactor.paymentContext.profileContextSyncTask?.value

        client.patchAttributesHandler = nil
        client.patchAttributionHandler = nil
        try await AppActor.shared.updateAttribution(network: "summer_net", campaign: "summer")

        let callsBeforeLogin = client.patchAttributionCalls.count
        XCTAssertEqual(
            client.patchAttributionCalls.last?.request.attribution.campaign,
            "summer"
        )

        client.loginHandler = { _ in
            AppActorLoginResult(
                appUserId: "user_b",
                customerInfo: AppActorCustomerInfo(appUserId: "user_b"),
                customerETag: nil,
                requestId: "req_login",
                signatureVerified: false
            )
        }
        _ = try await appactor.logIn(newAppUserId: "user_b")
        await appactor.paymentContext.profileContextSyncTask?.value
        try await appactor.flushPendingCustomerAttributeWritesForAllUsers()

        let postLoginCalls = Array(client.patchAttributionCalls.dropFirst(callsBeforeLogin))
        XCTAssertTrue(postLoginCalls.isEmpty)
        XCTAssertNil(appactor.customerAttributesManager.pendingBucket(appUserId: "user_b"))
        XCTAssertNil(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
    }

    func testPermanentlyRejectedAnonymousAttributionDoesNotClearTargetsQueuedAttribution() async throws {
        storage.setAppUserId("user_b")
        let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
        client.patchAttributesHandler = { _, _ in throw offline }
        client.patchAttributionHandler = { _, _ in throw offline }

        try await AppActor.shared.updateAttribution(network: "winter_net", campaign: "winter")
        try await appactor.logOut()
        await appactor.paymentContext.profileContextSyncTask?.value

        client.patchAttributesHandler = nil
        let invalid400 = AppActorError.serverError(
            httpStatus: 400,
            code: "BAD_ATTRIBUTION",
            message: nil,
            details: nil,
            requestId: nil
        )
        client.patchAttributionHandler = { appUserId, _ in
            if appUserId != "user_b" { throw invalid400 }
            return AppActorMutationResult(requestId: nil)
        }
        try await AppActor.shared.updateAttribution(network: "bad_net", campaign: "invalid")

        client.patchAttributionHandler = nil
        let callsBeforeLogin = client.patchAttributionCalls.count
        client.loginHandler = { _ in
            AppActorLoginResult(
                appUserId: "user_b",
                customerInfo: AppActorCustomerInfo(appUserId: "user_b"),
                customerETag: nil,
                requestId: "req_login",
                signatureVerified: false
            )
        }
        _ = try await appactor.logIn(newAppUserId: "user_b")
        await appactor.paymentContext.profileContextSyncTask?.value
        try await appactor.flushPendingCustomerAttributeWritesForAllUsers()

        let postLoginCalls = Array(client.patchAttributionCalls.dropFirst(callsBeforeLogin))
        XCTAssertEqual(postLoginCalls.map(\.appUserId), ["user_b"])
        XCTAssertEqual(postLoginCalls.first?.request.attribution.campaign, "winter")
        XCTAssertNil(appactor.customerAttributesManager.pendingBucket(appUserId: "user_b"))
    }

    func testLegacy024DeliveredAttributionsSeedsDeliveredUserIdsWhenAnotherBucketHasQueuedAttribution() throws {
        let queueStorage = InMemoryPaymentStorage()
        let legacyDeliveredJSON = """
        {
          "buckets": {
            "user_b": {
              "attributes": {},
              "unsetAttributeKeys": [],
              "integrationIdentifiers": {},
              "unsetIntegrationIdentifierKeys": [],
              "attribution": { "provider": "custom", "network": "winter_net", "campaign": "winter" },
              "updatedAt": 1700000000
            }
          },
          "customAttributionSnapshots": {
            "user_b": { "provider": "custom", "network": "winter_net", "campaign": "winter" },
            "anon_a": { "provider": "custom", "network": "summer_net", "campaign": "summer" }
          },
          "deliveredAttributions": {
            "anon_a": { "provider": "custom", "network": "summer_net", "campaign": "summer" }
          }
        }
        """
        queueStorage.set(legacyDeliveredJSON, forKey: AppActorPaymentStorageKey.customerAttributesQueue)

        let reloaded = AppActorCustomerAttributesManager(storage: queueStorage, client: client)
        reloaded.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(reloaded.pendingBucket(appUserId: "user_b")?.attribution)
        XCTAssertTrue(reloaded.pendingUserIds().isEmpty)
        XCTAssertNil(queueStorage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))

        // Also cover older format without deliveredAttributions key (only customAttributionSnapshots).
        let legacySnapshotOnlyJSON = """
        {
          "buckets": {
            "user_b": {
              "attributes": {},
              "unsetAttributeKeys": [],
              "integrationIdentifiers": {},
              "unsetIntegrationIdentifierKeys": [],
              "attribution": { "provider": "custom", "network": "winter_net", "campaign": "winter" },
              "updatedAt": 1700000000
            }
          },
          "customAttributionSnapshots": {
            "anon_a": { "provider": "custom", "network": "summer_net", "campaign": "summer" }
          }
        }
        """
        queueStorage.set(legacySnapshotOnlyJSON, forKey: AppActorPaymentStorageKey.customerAttributesQueue)

        let reloadedSnapshotOnly = AppActorCustomerAttributesManager(storage: queueStorage, client: client)
        reloadedSnapshotOnly.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(reloadedSnapshotOnly.pendingBucket(appUserId: "user_b")?.attribution)
        XCTAssertTrue(reloadedSnapshotOnly.pendingUserIds().isEmpty)
        XCTAssertNil(queueStorage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
    }

    func testMultiHopFoldedAttributionClearsTargetsStaleQueuedAttribution() async throws {
        let queueStorage = InMemoryPaymentStorage()
        let manager = AppActorCustomerAttributesManager(storage: queueStorage, client: client)
        let autumn = AppActorAttribution(provider: "custom", campaignName: "autumn")
        try manager.enqueueAttribution(appUserId: "user_c", attribution: autumn)

        let summer = AppActorAttribution(provider: "custom", campaignName: "summer")
        try manager.enqueueAttribution(appUserId: "anon_a", attribution: summer)
        try await manager.flush(appUserId: "anon_a")

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")
        manager.moveQueuedMutations(from: "user_b", to: "user_c")

        XCTAssertNil(manager.pendingBucket(appUserId: "user_c"))
        XCTAssertTrue(manager.pendingUserIds().isEmpty)
        XCTAssertNil(queueStorage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
    }

    func testUnsigned400DoesNotDropQueuedCustomerAttributes() async throws {
        let unsigned400 = AppActorError.serverError(
            httpStatus: 400,
            code: "PROXY_BAD_REQUEST",
            message: nil,
            details: nil,
            requestId: nil,
            isSignatureVerified: false
        )
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributesHandler = { _, _ in throw unsigned400 }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: ["plan": .string("pro")])

        try await manager.flush(appUserId: "user_1")

        XCTAssertEqual(
            manager.pendingBucket(appUserId: "user_1")?.attributes["plan"],
            .string("pro"),
            "Unsigned 400 from a proxy/captive portal must remain queued for retry"
        )
    }
}

private final class AuthorizedTrackingStub: NSObject {
    @objc class var trackingAuthorizationStatus: UInt { 3 }
}

private final class DeniedTrackingStub: NSObject {
    @objc class var trackingAuthorizationStatus: UInt { 2 }
}
