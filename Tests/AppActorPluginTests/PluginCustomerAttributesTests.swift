import XCTest
@_spi(AppActorPlugin) @testable import AppActor
@testable import AppActorPlugin

private final class PluginAttributesTestStorage: AppActorPaymentStorage, @unchecked Sendable {
    private var store: [String: String] = [:]
    private let lock = NSLock()

    func string(forKey key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return store[key]
    }

    func set(_ value: String?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            store[key] = value
        } else {
            store.removeValue(forKey: key)
        }
    }

    func remove(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        store.removeValue(forKey: key)
    }
}

private final class PluginAttributesTestClient: AppActorPaymentClientProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "plugin.attributes.client")

    private var _attributeCalls: [(String, AppActorSetAttributesRequest)] = []
    var attributeCalls: [(String, AppActorSetAttributesRequest)] { queue.sync { _attributeCalls } }

    private var _attributionCalls: [(String, AppActorUpdateAttributionRequest)] = []
    var attributionCalls: [(String, AppActorUpdateAttributionRequest)] { queue.sync { _attributionCalls } }

    private var _integrationIdentifierCalls: [(String, AppActorSetIntegrationIdentifiersRequest)] = []
    var integrationIdentifierCalls: [(String, AppActorSetIntegrationIdentifiersRequest)] {
        queue.sync { _integrationIdentifierCalls }
    }

    private var _deleteIntegrationIdentifierCalls: [(String, String)] = []
    var deleteIntegrationIdentifierCalls: [(String, String)] {
        queue.sync { _deleteIntegrationIdentifierCalls }
    }

    func login(_ request: AppActorLoginRequest) async throws -> AppActorLoginResult {
        AppActorLoginResult(appUserId: request.newAppUserId, customerInfo: AppActorCustomerInfo(appUserId: request.newAppUserId), customerETag: nil, requestId: nil, signatureVerified: false)
    }

    func getOfferings(eTag: String?) async throws -> AppActorOfferingsFetchResult {
        .fresh(AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []), eTag: nil, requestId: nil, signatureVerified: false)
    }

    func getCustomer(appUserId: String, eTag: String?) async throws -> AppActorCustomerFetchResult {
        .fresh(AppActorCustomerInfo(appUserId: appUserId), eTag: nil, requestId: nil, signatureVerified: false)
    }

    func getRemoteConfigs(appUserId: String?, appVersion: String?, country: String?, eTag: String?) async throws -> AppActorRemoteConfigFetchResult {
        .fresh([], eTag: nil, requestId: nil, signatureVerified: false)
    }

    func postReceipt(_ request: AppActorReceiptPostRequest) async throws -> AppActorReceiptPostResponse {
        AppActorReceiptPostResponse(status: "ok", requestId: nil)
    }

    func postRestore(_ request: AppActorRestoreRequest) async throws -> AppActorRestoreResult {
        AppActorRestoreResult(customerInfo: AppActorCustomerInfo(appUserId: request.appUserId), restoredCount: 0, transferred: false, recordedTransactionIds: [], requestId: nil, customerETag: nil, signatureVerified: false)
    }

    func patchAttributes(appUserId: String, request: AppActorSetAttributesRequest) async throws -> AppActorMutationResult {
        queue.sync { _attributeCalls.append((appUserId, request)) }
        return AppActorMutationResult(requestId: nil)
    }

    func deleteAttribute(appUserId: String, key: String) async throws -> AppActorMutationResult {
        AppActorMutationResult(requestId: nil)
    }

    func patchIntegrationIdentifiers(appUserId: String, request: AppActorSetIntegrationIdentifiersRequest) async throws -> AppActorMutationResult {
        queue.sync { _integrationIdentifierCalls.append((appUserId, request)) }
        return AppActorMutationResult(requestId: nil)
    }

    func deleteIntegrationIdentifier(appUserId: String, key: String) async throws -> AppActorMutationResult {
        queue.sync { _deleteIntegrationIdentifierCalls.append((appUserId, key)) }
        return AppActorMutationResult(requestId: nil)
    }

    func patchAttribution(appUserId: String, request: AppActorUpdateAttributionRequest) async throws -> AppActorMutationResult {
        queue.sync { _attributionCalls.append((appUserId, request)) }
        return AppActorMutationResult(requestId: nil)
    }

    func evaluateExperiments(appUserId: String, appVersion: String?, country: String?) async throws -> AppActorExperimentsEvaluateFetchResult {
        fatalError("unused")
    }

    func postExperimentExposure(appUserId: String, request: AppActorExperimentExposureRequestDTO) async throws -> Bool {
        fatalError("unused")
    }

    func postASAAttribution(_ request: AppActorASAAttributionRequest) async throws -> AppActorASAAttributionResponseDTO {
        fatalError("unused")
    }
}

@MainActor
final class PluginCustomerAttributesTests: XCTestCase {
    private var client: PluginAttributesTestClient!
    private var storage: PluginAttributesTestStorage!

    override func setUp() {
        super.setUp()
        client = PluginAttributesTestClient()
        storage = PluginAttributesTestStorage()
        let config = AppActorPaymentConfiguration(
            apiKey: "pk_test_plugin_attrs",
            baseURL: URL(string: "https://api.test.appactor.com")!
        )
        AppActor.shared.configureForTesting(config: config, client: client, storage: storage)
    }

    override func tearDown() async throws {
        await AppActor.shared.reset()
        client = nil
        storage = nil
        try await super.tearDown()
    }

    func testLogoutPreservesBooleanAcknowledgement() async throws {
        storage.setAppUserId("user")
        let json = await AppActorPlugin.shared.execute(method: "log_out", withJson: "{}")
        let envelope = try parseEnvelope(json)
        let success = try XCTUnwrap(envelope["success"] as? [String: Any])
        XCTAssertEqual(success["value"] as? Bool, true)
        XCTAssertTrue(AppActor.shared.isAnonymous)
    }

    func testLegacyCustomerDatesSurviveCacheAndPluginEncoding() throws {
        let json = """
        {
            "requestDate":"2026-01-01T00:00:00.125Z",
            "firstSeen":"2026-01-01T00:00:00Z",
            "subscriptions":{"premium":{"expiresDate":"2026-01-01T00:00:00.125Z"}},
            "nonSubscriptions":{"coins":[{"purchaseDate":"2026-01-01T00:00:00Z"}]}
        }
        """
        let info = try JSONDecoder().decode(AppActorCustomerInfo.self, from: Data(json.utf8))
        let cached = try JSONDecoder().decode(AppActorCustomerInfo.self, from: JSONEncoder().encode(info))
        XCTAssertEqual(info, cached)
        let data = try AppActorPluginCoder.encoder.encode(PluginCustomerInfo(from: cached))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["request_date"] as? String, "2026-01-01T00:00:00.125Z")
        XCTAssertEqual(payload["first_seen"] as? String, "2026-01-01T00:00:00.000Z")
        let subscriptions = try XCTUnwrap(payload["subscriptions"] as? [String: [String: Any]])
        XCTAssertEqual(subscriptions["premium"]?["expires_date"] as? String, "2026-01-01T00:00:00.125Z")
        let purchases = try XCTUnwrap(payload["non_subscriptions"] as? [String: [[String: Any]]])
        XCTAssertEqual(purchases["coins"]?.first?["purchase_date"] as? String, "2026-01-01T00:00:00.000Z")
    }

    func testSetAttributeRequestRoutesToNativeSDK() async throws {
        let json = await AppActorPlugin.shared.execute(
            method: "set_attribute",
            withJson: #"{"key":"tier","value":"gold"}"#
        )
        let envelope = try parseEnvelope(json)

        XCTAssertEqual(envelope["success"] as? Bool, true)
        XCTAssertEqual(client.attributeCalls.last?.1.attributes["tier"], .string("gold"))
    }

    func testUpdateAttributionRequestRoutesToNativeSDK() async throws {
        let json = await AppActorPlugin.shared.execute(
            method: "update_attribution",
            withJson: #"{"attribution":{"provider":"apple_search_ads","network":"apple_search_ads","campaign":"Launch","metadata":{"keyword":"swift"}}}"#
        )
        let envelope = try parseEnvelope(json)

        XCTAssertEqual(envelope["success"] as? Bool, true)
        XCTAssertEqual(client.attributionCalls.last?.1.attribution.network, "apple_search_ads")
        XCTAssertEqual(client.attributionCalls.last?.1.attribution.metadata["keyword"], .string("swift"))
    }

    func testUpdateAttributionRequestRejectsMissingProvider() async throws {
        let json = await AppActorPlugin.shared.execute(
            method: "update_attribution",
            withJson: #"{"attribution":{"campaign":"Launch"}}"#
        )
        let envelope = try parseEnvelope(json)

        XCTAssertNotEqual(envelope["success"] as? Bool, true)
        XCTAssertTrue(client.attributionCalls.isEmpty)
    }

    func testCollectIabTcfConsentUsesOnlyValidExplicitDefaultsValues() async throws {
        let defaults = UserDefaults.standard
        let key = "IABTCF_TCString"
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }

        func collect() async throws {
            let response = await AppActorPlugin.shared.execute(method: "collect_iab_tcf_consent", withJson: "{}")
            XCTAssertEqual(try parseEnvelope(response)["success"] as? Bool, true)
        }

        defaults.removeObject(forKey: key)
        try await collect()
        for invalid: Any in [123, "", "aa..bb", "space here", "a\n", "x!", String(repeating: "a", count: 1025)] {
            defaults.set(invalid, forKey: key)
            try await collect()
        }
        XCTAssertTrue(client.attributeCalls.isEmpty)
        defaults.set("CO.test-1_2", forKey: key)
        try await collect()
        XCTAssertEqual(client.attributeCalls.map { $0.1.attributes }, [["$tcString": "CO.test-1_2"]])
    }

    func testAdConsentBridge() async throws {
        let response = await AppActorPlugin.shared.execute(
            method: "set_ad_consent", withJson: #"{"adUserData":false,"adPersonalization":true,"tcString":"CO.test"}"#
        )
        XCTAssertEqual(try parseEnvelope(response)["success"] as? Bool, true)
        XCTAssertEqual(client.attributeCalls.last?.1.attributes,
                       ["$adUserData": false, "$adPersonalization": true, "$tcString": "CO.test"])
    }

    private func bridgeContract() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("contract/bridge.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testHybridWireRequestsReachNativeAndPreservePluginErrors() async throws {
        let contract = try bridgeContract()
        for group in ["calls", "errors"] {
            for call in try XCTUnwrap(contract[group] as? [[String: Any]]) {
                let method = try XCTUnwrap(call["method"] as? String)
                let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(call["payload"]))
                let response = await AppActorPlugin.shared.execute(method: method, withJson: String(decoding: data, as: UTF8.self))
                let envelope = try parseEnvelope(response)
                if group == "errors" {
                    let error = try XCTUnwrap(envelope["error"] as? [String: Any])
                    XCTAssertEqual(error["code"] as? Int, call["code"] as? Int, method)
                } else {
                    XCTAssertEqual(envelope["success"] as? Bool, true, method)
                }
            }
        }
        XCTAssertEqual(client.attributionCalls.count, 1)
        XCTAssertEqual(client.attributionCalls.first?.1.attribution.clickId, "t")
        XCTAssertEqual(client.attributionCalls.first?.1.attribution.campaign, "yaz 🔥")
        XCTAssertEqual(client.integrationIdentifierCalls.count, 1)
        XCTAssertEqual(client.integrationIdentifierCalls.first?.0, client.attributionCalls.first?.0)
        XCTAssertEqual(client.integrationIdentifierCalls.first?.1.integrationIdentifiers["gclid"], "g")
    }

    func testHybridAttributionURLVectors() throws {
        let rows = try XCTUnwrap(bridgeContract()["urls"] as? [[String: Any]])
        for row in rows {
            let prefix = try XCTUnwrap(row["url"] as? String)
            let url = prefix + String(repeating: "x", count: try XCTUnwrap(row["pad"] as? Int))
            let link = AttributionURL(url)
            XCTAssertEqual(link != nil, row["accepted"] as? Bool, prefix)
            XCTAssertEqual(link?.attribution.clickId, row["clickId"] as? String, prefix)
            XCTAssertEqual(link?.attribution.campaign, row["campaign"] as? String, prefix)
        }
    }

    func testIntegrationIdentifierWireContract() async throws {
        let contract = try bridgeContract()
        let method = try XCTUnwrap(contract["identifierMethod"] as? String)
        let expected = try XCTUnwrap(contract["identifiers"] as? [String])
        XCTAssertEqual(expected.count, 53)
        XCTAssertEqual(AppActorIntegrationIdentifier.allCases.map(\.rawValue), expected)
        for key in expected {
            let result = await AppActorPlugin.shared.execute(
                method: method, withJson: #"{"type":"\#(key)","value":"id"}"#
            )
            XCTAssertEqual(try parseEnvelope(result)["success"] as? Bool, true)
            if key == "idfa" {
                XCTAssertNil(client.integrationIdentifierCalls.last?.1.integrationIdentifiers[key])
            } else {
                XCTAssertEqual(client.integrationIdentifierCalls.last?.1.integrationIdentifiers, [key: "id"])
            }
        }
    }

    func testSetIntegrationIdentifierSupportsKeyAndTypeAndNullClear() async throws {
        let missingValue = await AppActorPlugin.shared.execute(
            method: "set_integration_identifier",
            withJson: #"{"key":"firebase_app_instance_id"}"#
        )
        let missingEnvelope = try parseEnvelope(missingValue)
        XCTAssertNotEqual(missingEnvelope["success"] as? Bool, true)

        let byKey = await AppActorPlugin.shared.execute(
            method: "set_integration_identifier",
            withJson: #"{"key":"firebase_app_instance_id","value":"fid_123"}"#
        )
        XCTAssertEqual(try parseEnvelope(byKey)["success"] as? Bool, true)
        XCTAssertEqual(
            client.integrationIdentifierCalls.last?.1.integrationIdentifiers["firebase_app_instance_id"],
            "fid_123"
        )

        let byType = await AppActorPlugin.shared.execute(
            method: "set_integration_identifier",
            withJson: #"{"type":"adjust_adid","value":"adj_456"}"#
        )
        XCTAssertEqual(try parseEnvelope(byType)["success"] as? Bool, true)
        XCTAssertEqual(
            client.integrationIdentifierCalls.last?.1.integrationIdentifiers["adjust_adid"],
            "adj_456"
        )

        let explicitNull = await AppActorPlugin.shared.execute(
            method: "set_integration_identifier",
            withJson: #"{"key":"firebase_app_instance_id","value":null}"#
        )
        XCTAssertEqual(try parseEnvelope(explicitNull)["success"] as? Bool, true)
        XCTAssertEqual(client.deleteIntegrationIdentifierCalls.last?.1, "firebase_app_instance_id")
    }

    func testReservedProfileHelpersRequireValueFieldButAllowNullClear() async throws {
        let cases = [
            ("set_email", #"{"unexpected":"x"}"#, #"{"email":null}"#),
            ("set_display_name", #"{}"#, #"{"display_name":null}"#),
            ("set_phone_number", #"{}"#, #"{"phone_number":null}"#),
            ("set_push_token", #"{}"#, #"{"push_token":null}"#),
        ]

        for (method, missingPayload, nullPayload) in cases {
            let missing = await AppActorPlugin.shared.execute(method: method, withJson: missingPayload)
            let missingEnvelope = try parseEnvelope(missing)
            XCTAssertNotEqual(missingEnvelope["success"] as? Bool, true, "\(method) should reject missing value")

            let explicitNull = await AppActorPlugin.shared.execute(method: method, withJson: nullPayload)
            let nullEnvelope = try parseEnvelope(explicitNull)
            XCTAssertEqual(nullEnvelope["success"] as? Bool, true, "\(method) should allow explicit null clear")
        }
    }

    func testRemovedAttributionShortcutMethodsReturnUnknownMethod() async throws {
        let removedMethods = [
            "set_media_source",
            "set_campaign",
            "set_ad_group",
            "set_ad",
            "set_keyword",
            "set_creative",
        ]

        for method in removedMethods {
            XCTAssertFalse(
                AppActorPlugin.shared.registeredMethods.contains(method),
                "\(method) must not remain registered"
            )
            let json = await AppActorPlugin.shared.execute(
                method: method,
                withJson: #"{"value":"test"}"#
            )
            let envelope = try parseEnvelope(json)
            XCTAssertNil(envelope["success"], "\(method) must not succeed")
            let error = try XCTUnwrap(envelope["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? Int, AppActorPluginError.unknownMethod)
        }
    }

    func testUpdateAttributionRequestPreservesSnakeCaseAcquisitionFields() async throws {
        let json = await AppActorPlugin.shared.execute(
            method: "update_attribution",
            withJson: #"{"provider":"custom","provider_name":"facebook","campaign_id":"cmp_123","campaign_name":"Spring","ad_group":"Retargeting","click_id":"click_123","attributed_at":"2026-05-16T12:00:00.000Z"}"#
        )
        let envelope = try parseEnvelope(json)
        let attribution = try XCTUnwrap(client.attributionCalls.last?.1.attribution)

        XCTAssertEqual(envelope["success"] as? Bool, true)
        XCTAssertEqual(attribution.provider, "custom")
        XCTAssertEqual(attribution.providerName, "facebook")
        XCTAssertEqual(attribution.campaignId, "cmp_123")
        XCTAssertEqual(attribution.campaignName, "Spring")
        XCTAssertEqual(attribution.campaign, "Spring")
        XCTAssertEqual(attribution.adGroup, "Retargeting")
        XCTAssertEqual(attribution.clickId, "click_123")
        XCTAssertEqual(attribution.attributedAt, "2026-05-16T12:00:00.000Z")
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any])
    }
}
