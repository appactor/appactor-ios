import XCTest
@testable import AppActor

@MainActor
final class CustomerAttributesTests: XCTestCase {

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

    func testRejectedAttributionRollsBackToTheLastDeliveredOne() async throws {
        let invalid = AppActorError.serverError(httpStatus: 400, code: "VALIDATION_FAILED", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributionHandler = { _, request in
            if request.attribution.keyword == "bad" { throw invalid }
            return AppActorMutationResult(requestId: nil)
        }
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage(), client: rejectingClient)

        // Nothing delivered yet: a rejected attribution leaves an empty merge base.
        let firstRejected = manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(keyword: "bad"))
        try manager.enqueueAttribution(appUserId: "user_1", attribution: firstRejected)
        try await manager.flush(appUserId: "user_1")
        XCTAssertNil(manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution()).keyword)

        let delivered = manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(network: "facebook"))
        try manager.enqueueAttribution(appUserId: "user_1", attribution: delivered)
        try await manager.flush(appUserId: "user_1")
        let rejected = manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(keyword: "bad"))
        try manager.enqueueAttribution(appUserId: "user_1", attribution: rejected)
        try await manager.flush(appUserId: "user_1")

        let next = manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(campaign: "launch"))

        // The server replaces the whole attribution, so the delivered network must still be sent.
        XCTAssertEqual(next.network, "facebook")
        XCTAssertNil(next.keyword)
        XCTAssertEqual(next.campaign, "launch")
    }

    func testQueueSavedBeforeDeliveredAttributionsStillLoads() async throws {
        let queueStorage = InMemoryPaymentStorage()
        let manager = AppActorCustomerAttributesManager(storage: queueStorage)
        try manager.enqueueAttributes(appUserId: "user_1", attributes: ["plan": .string("pro")])
        // A snapshot with no attribution queued behind it: the old SDK delivered it.
        _ = manager.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(network: "facebook"))
        let raw = try XCTUnwrap(queueStorage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        json.removeValue(forKey: "deliveredAttributions")
        let oldFormat = try JSONSerialization.data(withJSONObject: json)
        queueStorage.set(String(decoding: oldFormat, as: UTF8.self), forKey: AppActorPaymentStorageKey.customerAttributesQueue)

        let invalid = AppActorError.serverError(httpStatus: 400, code: "VALIDATION_FAILED", message: nil, details: nil, requestId: nil)
        let rejectingClient = MockPaymentClient()
        rejectingClient.patchAttributionHandler = { _, _ in throw invalid }
        let reloaded = AppActorCustomerAttributesManager(storage: queueStorage, client: rejectingClient)
        XCTAssertEqual(reloaded.pendingBucket(appUserId: "user_1")?.attributes["plan"], .string("pro"))

        let rejected = reloaded.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution(keyword: "bad"))
        try reloaded.enqueueAttribution(appUserId: "user_1", attribution: rejected)
        try await reloaded.flush(appUserId: "user_1")

        // The rejection rolls back to what the old SDK delivered, not to nothing.
        XCTAssertEqual(reloaded.mergeCustomAttribution(appUserId: "user_1", patch: AppActorAttribution()).network, "facebook")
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

        _ = try await appactor.logOut()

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

		func testRevenueCatStyleIntegrationAndAttributionHelpers() async throws {
			try await appactor.setAppsflyerID("af_123")
			try await appactor.setAdjustID("adj_123")
			try await appactor.setMediaSource("facebook")
			try await appactor.setCampaign("spring_sale")

        XCTAssertEqual(
            client.patchIntegrationIdentifiersCalls.map { $0.request.integrationIdentifiers },
            [
                ["appsflyer_id": "af_123"],
                ["adjust_adid": "adj_123"],
            ]
        )
		XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.provider, "custom")
		XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.providerName, "facebook")
		XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.network, "facebook")
		XCTAssertEqual(client.patchAttributionCalls[0].request.attribution.source, "facebook")
		XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.provider, "custom")
		XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.providerName, "facebook")
		XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.network, "facebook")
		XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.source, "facebook")
			XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.campaignName, "spring_sale")
			XCTAssertEqual(client.patchAttributionCalls[1].request.attribution.campaign, "spring_sale")
		}

        func testAttributionHelperNilClearsSelectedFields() async throws {
            try await appactor.setMediaSource("facebook")
            try await appactor.setCampaign("spring_sale")
            try await appactor.setMediaSource(nil)

            let request = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
            XCTAssertEqual(request.provider, "custom")
            XCTAssertNil(request.providerName)
            XCTAssertNil(request.network)
            XCTAssertNil(request.source)
            XCTAssertEqual(request.campaignName, "spring_sale")
            XCTAssertEqual(request.campaign, "spring_sale")
        }

        func testAttributionHelperNilClearSurvivesPersistedQueueRoundtrip() async throws {
            let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
            client.patchAttributionHandler = { _, _ in throw offline }

            try await appactor.setMediaSource("facebook")
            try await appactor.setCampaign("spring_sale")
            try await appactor.setMediaSource(nil)

            let appUserId = try XCTUnwrap(storage.currentAppUserId)
            let rawQueue = try XCTUnwrap(storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue))
            XCTAssertFalse(rawQueue.contains("facebook"))

            var keywordPatch = AppActorAttribution()
            keywordPatch.provider = "custom"
            keywordPatch.keyword = "swift"

            let relaunchedManager = AppActorCustomerAttributesManager(storage: storage, client: client)
            let merged = relaunchedManager.mergeCustomAttribution(
                appUserId: appUserId,
                patch: keywordPatch
            )

            XCTAssertEqual(merged.provider, "custom")
            XCTAssertNil(merged.providerName)
            XCTAssertNil(merged.network)
            XCTAssertNil(merged.source)
            XCTAssertEqual(merged.campaignName, "spring_sale")
            XCTAssertEqual(merged.campaign, "spring_sale")
            XCTAssertEqual(merged.keyword, "swift")
        }

	func testDirectAttributionUpdateRefreshesHelperMergeSnapshot() async throws {
			try await appactor.setMediaSource("facebook")
			try await appactor.updateAttribution(network: "tiktok", source: "tiktok")
		try await appactor.setCampaign("spring_sale")

		let request = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
		XCTAssertEqual(request.providerName, "tiktok")
		XCTAssertEqual(request.network, "tiktok")
		XCTAssertEqual(request.source, "tiktok")
		XCTAssertEqual(request.campaignName, "spring_sale")
		XCTAssertEqual(request.campaign, "spring_sale")
	}

	func testAttributionHelperMergeUsesQueuedPayloadAfterTransientFailure() async throws {
		let offline = AppActorError.networkError(URLError(.notConnectedToInternet))
		client.patchAttributionHandler = { _, _ in throw offline }

		try await appactor.setMediaSource("facebook")

		let appUserId = try XCTUnwrap(storage.currentAppUserId)
		let queued = try XCTUnwrap(appactor.customerAttributesManager.pendingBucket(appUserId: appUserId)?.attribution)
		XCTAssertEqual(queued.providerName, "facebook")
		XCTAssertEqual(queued.network, "facebook")
		XCTAssertEqual(queued.source, "facebook")

		client.patchAttributionHandler = nil
		try await appactor.setCampaign("spring_sale")

		let request = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
		XCTAssertEqual(request.provider, "custom")
		XCTAssertEqual(request.providerName, "facebook")
		XCTAssertEqual(request.network, "facebook")
		XCTAssertEqual(request.source, "facebook")
		XCTAssertEqual(request.campaignName, "spring_sale")
		XCTAssertEqual(request.campaign, "spring_sale")
	}

	func testAttributionHelperMergeUsesPersistedSnapshotAfterRelaunch() async throws {
		let manager = AppActorCustomerAttributesManager(storage: storage, client: client)
		let first = AppActorAttribution(
			provider: "custom",
			providerName: "facebook",
			campaignName: nil,
			keyword: nil,
			metadata: ["source_detail": "organic_social"]
		)
		try manager.enqueueAttribution(appUserId: "user_a", attribution: first)
		try await manager.flush(appUserId: "user_a")

		let relaunchedManager = AppActorCustomerAttributesManager(storage: storage, client: client)
		let merged = relaunchedManager.mergeCustomAttribution(
			appUserId: "user_a",
			patch: AppActorAttribution(provider: "custom", campaignName: "spring_sale")
		)

		XCTAssertNil(relaunchedManager.pendingBucket(appUserId: "user_a"))
		XCTAssertEqual(merged.provider, "custom")
		XCTAssertEqual(merged.providerName, "facebook")
		XCTAssertEqual(merged.campaignName, "spring_sale")
		XCTAssertEqual(merged.campaign, "spring_sale")
		XCTAssertEqual(merged.metadata["source_detail"], .string("organic_social"))
	}

	func testInvalidAttributionHelperInputDoesNotPoisonMergeSnapshot() async throws {
		try await appactor.setMediaSource("facebook")

		await XCTAssertThrowsErrorAsync(try await appactor.setCampaign(" spring_sale")) { error in
			XCTAssertTrue(String(describing: error).contains("campaign"))
		}

		try await appactor.setAdGroup("retargeting")

		let request = try XCTUnwrap(client.patchAttributionCalls.last?.request.attribution)
		XCTAssertEqual(request.providerName, "facebook")
		XCTAssertEqual(request.network, "facebook")
		XCTAssertEqual(request.source, "facebook")
		XCTAssertNil(request.campaignName)
		XCTAssertNil(request.campaign)
		XCTAssertEqual(request.adGroupName, "retargeting")
		XCTAssertEqual(request.adGroup, "retargeting")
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

    func testAttributionMergeBaseMovesWithTheFoldedUserWhenNothingIsQueued() {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        var campaign = AppActorAttribution()
        campaign.campaignName = "summer"
        _ = manager.mergeCustomAttribution(appUserId: "anon_a", patch: campaign)

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        var source = AppActorAttribution()
        source.source = "fb"
        XCTAssertEqual(manager.mergeCustomAttribution(appUserId: "user_b", patch: source).campaignName, "summer")
    }

    func testFoldedUsersAttributionReplacesTheTargetsOlderQueuedOne() throws {
        let manager = AppActorCustomerAttributesManager(storage: InMemoryPaymentStorage())
        var winter = AppActorAttribution()
        winter.campaignName = "winter"
        try manager.enqueueAttribution(appUserId: "user_b", attribution: winter)
        var summer = AppActorAttribution()
        summer.campaignName = "summer"
        _ = manager.mergeCustomAttribution(appUserId: "anon_a", patch: summer)

        manager.moveQueuedMutations(from: "anon_a", to: "user_b")

        XCTAssertNil(manager.pendingBucket(appUserId: "user_b")?.attribution, "The older queued attribution is not sent")
        XCTAssertEqual(manager.mergeCustomAttribution(appUserId: "user_b", patch: AppActorAttribution()).campaignName, "summer")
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
