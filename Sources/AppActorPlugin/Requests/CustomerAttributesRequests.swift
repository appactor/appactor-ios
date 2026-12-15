import Foundation
import AppActor

private struct AppActorPluginDynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

private func decodeRequiredNullableString(
    from decoder: Decoder,
    method: String,
    keys: [String]
) throws -> String? {
    let container = try decoder.container(keyedBy: AppActorPluginDynamicCodingKey.self)
    for key in keys {
        let codingKey = AppActorPluginDynamicCodingKey(key)
        if container.contains(codingKey) {
            return try container.decodeIfPresent(String.self, forKey: codingKey)
        }
    }
    let firstKey = AppActorPluginDynamicCodingKey(keys.first ?? "value")
    throw DecodingError.keyNotFound(
        firstKey,
        DecodingError.Context(
            codingPath: decoder.codingPath,
            debugDescription: "\(method) requires one of: \(keys.joined(separator: ", ")); pass null to clear."
        )
    )
}

struct SetAttributesRequest: AppActorPluginRequest {
    static let method = "set_attributes"

    let attributes: [String: AppActorAttributeValue]

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setAttributes(attributes)
        return .successVoid
    }
}

struct SetAttributeRequest: AppActorPluginRequest {
    static let method = "set_attribute"

    let key: String
    let value: AppActorAttributeValue

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setAttribute(key, value: value)
        return .successVoid
    }
}

struct UnsetAttributeRequest: AppActorPluginRequest {
    static let method = "unset_attribute"

    let key: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.unsetAttribute(key)
        return .successVoid
    }
}

struct SetEmailRequest: AppActorPluginRequest {
    static let method = "set_email"

    let email: String?

    init(from decoder: Decoder) throws {
        email = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", "email"]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setEmail(email)
        return .successVoid
    }
}

struct SetDisplayNameRequest: AppActorPluginRequest {
    static let method = "set_display_name"

    let displayName: String?

    private enum CodingKeys: String, CodingKey {
        case displayName
        case displayNameSnake = "display_name"
    }

    init(from decoder: Decoder) throws {
        displayName = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", CodingKeys.displayName.rawValue, CodingKeys.displayNameSnake.rawValue]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setDisplayName(displayName)
        return .successVoid
    }
}

struct SetPhoneNumberRequest: AppActorPluginRequest {
    static let method = "set_phone_number"

    let phoneNumber: String?

    private enum CodingKeys: String, CodingKey {
        case phoneNumber
        case phoneNumberSnake = "phone_number"
    }

    init(from decoder: Decoder) throws {
        phoneNumber = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", CodingKeys.phoneNumber.rawValue, CodingKeys.phoneNumberSnake.rawValue]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setPhoneNumber(phoneNumber)
        return .successVoid
    }
}

struct SetPushTokenRequest: AppActorPluginRequest {
    static let method = "set_push_token"

    let pushToken: String?

    private enum CodingKeys: String, CodingKey {
        case pushToken
        case pushTokenSnake = "push_token"
    }

    init(from decoder: Decoder) throws {
        pushToken = try decodeRequiredNullableString(
            from: decoder,
            method: Self.method,
            keys: ["value", CodingKeys.pushToken.rawValue, CodingKeys.pushTokenSnake.rawValue]
        )
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setPushToken(pushToken)
        return .successVoid
    }
}

struct SetAdConsentRequest: AppActorPluginRequest {
    static let method = "set_ad_consent"
    let adUserData: Bool?
    let adPersonalization: Bool?
    let tcString: String?

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setAdConsent(
            adUserData: adUserData, adPersonalization: adPersonalization, tcString: tcString
        )
        return .successVoid
    }
}

struct CollectAttributionFromUrlRequest: AppActorPluginRequest {
    static let method = "collect_attribution_from_url"
    let url: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.collectAttributionFromUrl(url)
        return .successVoid
    }
}

struct CollectIabTcfConsentRequest: AppActorPluginRequest {
    static let method = "collect_iab_tcf_consent"

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.collectIabTcfConsent()
        return .successVoid
    }
}

struct CollectDeviceIdentifiersRequest: AppActorPluginRequest {
    static let method = "collect_device_identifiers"

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.collectDeviceIdentifiers()
        return .successVoid
    }
}

struct SetIntegrationIdentifierRequest: AppActorPluginRequest {
    static let method = "set_integration_identifier"

    let key: String
    let value: String?

    private enum CodingKeys: String, CodingKey {
        case key
        case type
        case value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decodeIfPresent(String.self, forKey: .key)
            ?? container.decode(String.self, forKey: .type)
        guard container.contains(.value) else {
            throw DecodingError.keyNotFound(
                CodingKeys.value,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "set_integration_identifier requires value; pass null to clear."
                )
            )
        }
        value = try container.decodeIfPresent(String.self, forKey: .value)
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.setIntegrationIdentifier(key, value: value)
        return .successVoid
    }
}

struct UpdateAttributionRequest: AppActorPluginRequest {
    static let method = "update_attribution"

    let attribution: AppActorAttribution

    private enum CodingKeys: String, CodingKey {
        case attribution
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let attribution = try container.decodeIfPresent(AppActorAttribution.self, forKey: .attribution) {
            self.attribution = attribution
        } else {
            self.attribution = try AppActorAttribution(from: decoder)
        }
    }

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.updateAttribution(attribution)
        return .successVoid
    }
}
