import Foundation
import StoreKit
import CryptoKit
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Customer Attributes Public API

extension AppActor {
    public func setAttributes(_ attributes: [String: AppActorAttributeValue]) async throws {
        try validateAttributes(attributes, allowReserved: false)
        try await enqueueAttributes(attributes)
    }

    public func setAttribute(_ key: String, value: AppActorAttributeValue) async throws {
        try AppActorAttributeKey.validateCustom(key)
        try AppActorAttributeKey.validateValue(value, key: key)
        try await enqueueAttributes([key: value])
    }

    public func unsetAttribute(_ key: String) async throws {
        try AppActorAttributeKey.validateCustom(key)
        try await enqueueAttributes([:], unsetKeys: [key])
    }

    public func setEmail(_ email: String?) async throws {
        if let email {
            try AppActorAttributeKey.validateEmail(email)
        }
        try await setReservedAttribute(AppActorAttributeKey.email, value: email.map { .string($0) })
    }

    public func setDisplayName(_ displayName: String?) async throws {
        try await setReservedAttribute(AppActorAttributeKey.displayName, value: displayName.map { .string($0) })
    }

    public func setPhoneNumber(_ phoneNumber: String?) async throws {
        if let phoneNumber {
            try AppActorAttributeKey.validatePhoneNumber(phoneNumber)
        }
        try await setReservedAttribute(AppActorAttributeKey.phoneNumber, value: phoneNumber.map { .string($0) })
    }

    public func setPushToken(_ pushToken: String?) async throws {
        try await setReservedAttribute(AppActorAttributeKey.apnsToken, value: pushToken.map { .string($0) })
    }

    public func setPushToken(_ pushToken: Data) async throws {
        try await setPushToken(pushToken.lowercaseHexString)
    }

    /// Collects system profile context plus optional device/customer identifiers
    /// that are not sent by default.
    ///
    /// AppActor does not collect IDFV automatically. Calling this method may send
    /// `$idfv` on supported iOS devices. The host app remains responsible for
    /// its App Store privacy disclosure when it opts in to identifier collection.
    public func collectDeviceIdentifiers() async throws {
        try await collectSystemProfileContext(includeDeviceIdentifiers: true)
    }

    func collectAutomaticProfileContext() async throws {
        try await collectSystemProfileContext(includeDeviceIdentifiers: false, gateOnFingerprint: true)
    }

    func collectAutomaticProfileContextIfCurrent(appUserId: String) async throws {
        try await collectSystemProfileContext(
            includeDeviceIdentifiers: false,
            targetAppUserId: appUserId,
            requireCurrentIdentity: true,
            gateOnFingerprint: true
        )
    }

    private func collectSystemProfileContext(
        includeDeviceIdentifiers: Bool,
        targetAppUserId: String? = nil,
        requireCurrentIdentity: Bool = false,
        gateOnFingerprint: Bool = false
    ) async throws {
        var attributes: [String: AppActorAttributeValue] = [:]

        attributes[AppActorAttributeKey.sdkVersion] = .string(AppActorSDK.version)
        attributes[AppActorAttributeKey.platform] = .string(Self.platformName)
        if let platformInfo = paymentConfig?.options.platformInfo {
            let platformFlavor = platformInfo.flavor.trimmingCharacters(in: .whitespacesAndNewlines)
            if !platformFlavor.isEmpty {
                attributes[AppActorAttributeKey.platformFlavor] = .string(platformFlavor)
            }
            if let platformVersion = platformInfo.version?.trimmingCharacters(in: .whitespacesAndNewlines),
               !platformVersion.isEmpty {
                attributes[AppActorAttributeKey.platformVersion] = .string(platformVersion)
            }
        }
        attributes[AppActorAttributeKey.locale] = .string(Locale.current.identifier)
        attributes[AppActorAttributeKey.timezone] = .string(TimeZone.current.identifier)
        attributes[AppActorAttributeKey.osVersion] = .string(Self.osVersion)

        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            attributes[AppActorAttributeKey.bundleId] = .string(bundleId)
        }
        if let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !appVersion.isEmpty {
            attributes[AppActorAttributeKey.appVersion] = .string(appVersion)
        }
        if let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !appBuild.isEmpty {
            attributes[AppActorAttributeKey.appBuild] = .string(appBuild)
        }
        if let deviceModel = Self.deviceModelName, !deviceModel.isEmpty {
            attributes[AppActorAttributeKey.deviceModel] = .string(deviceModel)
        }
        if let localeCountry = Self.localeCountryCode {
            attributes[AppActorAttributeKey.localeCountry] = .string(localeCountry)
        }
        if let storefrontCountry = await Self.currentStorefrontCountryCode() {
            attributes[AppActorAttributeKey.storefrontCountry] = .string(storefrontCountry)
        }
        if let attConsentStatus = Self.attConsentStatus {
            attributes[AppActorAttributeKey.attConsentStatus] = .string(attConsentStatus)
        }

        #if canImport(UIKit) && !os(watchOS)
        if includeDeviceIdentifiers, let idfv = UIDevice.current.identifierForVendor?.uuidString {
            attributes[AppActorAttributeKey.idfv] = .string(idfv)
        }
        #endif

        guard !attributes.isEmpty else {
            Log.customer.debug("No supported profile context values found on this platform")
            return
        }
        try validateAttributes(attributes, allowReserved: true)

        let effectiveAppUserId = try targetAppUserId ?? attributesAppUserId()
        if requireCurrentIdentity, paymentStorage?.currentAppUserId != effectiveAppUserId {
            return
        }

        // Change-detection: skip the redundant automatic-attribute PATCH when the device
        // context is identical to what was last confirmed delivered for this user.
        let fingerprint = gateOnFingerprint ? Self.profileContextFingerprint(attributes) : nil
        if let fingerprint,
           paymentStorage?.automaticProfileContextFingerprint(appUserId: effectiveAppUserId) == fingerprint {
            Log.customer.debug("Automatic profile context unchanged since last delivery — skipping attribute write")
            return
        }

        try customerAttributesManager.enqueueAttributes(
            appUserId: effectiveAppUserId,
            attributes: attributes
        )
        try await flushIfConfigured(appUserId: effectiveAppUserId)

        // Persist the fingerprint only once the bucket is actually delivered (queue drained),
        // not merely "flush didn't throw" — `flush` swallows transient errors and leaves the
        // bucket queued, so a transient failure must re-send on the next launch.
        if let fingerprint,
           customerAttributesManager.pendingBucket(appUserId: effectiveAppUserId)?.isEmpty ?? true {
            paymentStorage?.setAutomaticProfileContextFingerprint(fingerprint, appUserId: effectiveAppUserId)
        }
    }

    /// Stable fingerprint of an automatic device-attribute bucket.
    ///
    /// Deterministic across launches (sorted-key JSON + SHA-256), unlike Swift's
    /// per-process `Hashable`. Used to skip the redundant per-launch attribute write
    /// when the device context hasn't changed.
    static func profileContextFingerprint(_ attributes: [String: AppActorAttributeValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(attributes) else { return "" }
        return Data(SHA256.hash(data: data)).lowercaseHexString
    }

    public func setIntegrationIdentifier(_ key: String, value: String?) async throws {
        try AppActorAttributeKey.validateIntegrationIdentifier(key)
        guard let value else {
            try await unsetIntegrationIdentifier(key)
            return
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try await unsetIntegrationIdentifier(key)
            return
        }
        guard trimmed == value else {
            throw AppActorError.validationError("Integration identifier value must not be empty or padded with whitespace")
        }
        guard value.utf8.count <= 1024 else {
            throw AppActorError.validationError("Integration identifier value must be at most 1024 bytes")
        }

        let appUserId = try attributesAppUserId()
        try customerAttributesManager.enqueueIntegrationIdentifier(
            appUserId: appUserId,
            key: key,
            value: value
        )
        try await flushIfConfigured(appUserId: appUserId)
    }

    public func unsetIntegrationIdentifier(_ key: String) async throws {
        try AppActorAttributeKey.validateIntegrationIdentifier(key)
        let appUserId = try attributesAppUserId()
        try customerAttributesManager.unsetIntegrationIdentifier(
            appUserId: appUserId,
            key: key
        )
        try await flushIfConfigured(appUserId: appUserId)
    }

    public func setIntegrationIdentifier(_ type: AppActorIntegrationIdentifier, value: String?) async throws {
        try await setIntegrationIdentifier(type.rawValue, value: value)
    }

    public func unsetIntegrationIdentifier(_ type: AppActorIntegrationIdentifier) async throws {
        try await unsetIntegrationIdentifier(type.rawValue)
    }

    public func updateAttribution(_ attribution: AppActorAttribution) async throws {
        try validateAttribution(attribution)
        let appUserId = try attributesAppUserId()
        try customerAttributesManager.enqueueAttribution(appUserId: appUserId, attribution: attribution)
        try await flushIfConfigured(appUserId: appUserId)
    }

    public func updateAttribution(
        network: String? = nil,
        source: String? = nil,
        medium: String? = nil,
        campaign: String? = nil,
        adGroup: String? = nil,
        ad: String? = nil,
        keyword: String? = nil,
        creative: String? = nil,
        clickId: String? = nil,
        metadata: [String: AppActorAttributeValue] = [:]
    ) async throws {
        try await updateAttribution(AppActorAttribution(
            network: network,
            source: source,
            medium: medium,
            campaign: campaign,
            adGroup: adGroup,
            ad: ad,
            keyword: keyword,
            creative: creative,
            clickId: clickId,
            metadata: metadata
        ))
    }

    func flushPendingCustomerAttributeWritesForCurrentUser() async throws {
        guard let appUserId = paymentStorage?.currentAppUserId else { return }
        try await customerAttributesManager.flush(appUserId: appUserId)
    }

    func flushPendingCustomerAttributeWritesForAllUsers() async throws {
        for appUserId in customerAttributesManager.pendingUserIds() {
            do {
                try await customerAttributesManager.flush(appUserId: appUserId)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.customer.warn("Customer attribute flush failed for pending user \(String(appUserId.prefix(8)))…; keeping queued mutations")
            }
        }
    }

    private func setReservedAttribute(_ key: String, value: AppActorAttributeValue?) async throws {
        try AppActorAttributeKey.validateReserved(key)
        if let value {
            try AppActorAttributeKey.validateValue(value, key: key)
            try await enqueueAttributes([key: value])
        } else {
            try await enqueueAttributes([:], unsetKeys: [key])
        }
    }

    private func enqueueAttributes(
        _ attributes: [String: AppActorAttributeValue],
        unsetKeys: [String] = []
    ) async throws {
        let appUserId = try attributesAppUserId()
        try customerAttributesManager.enqueueAttributes(
            appUserId: appUserId,
            attributes: attributes,
            unsetKeys: unsetKeys
        )
        try await flushIfConfigured(appUserId: appUserId)
    }

    /// The user attribute writes are queued for. Before the first unlock after a reboot the
    /// stored identity reads as missing, so no anonymous ID is minted then.
    private func attributesAppUserId() throws -> String {
        if customerAttributesManager.currentAppUserId == nil, !AppActorProtectedData.isAvailable() {
            throw AppActorError.notAvailable("The stored identity can't be read until the device is unlocked for the first time after boot")
        }
        return customerAttributesManager.ensureAppUserId()
    }

    private func flushIfConfigured(appUserId: String) async throws {
        guard paymentLifecycle == .configured else { return }
        try await customerAttributesManager.flush(appUserId: appUserId)
    }

    private func validateAttributes(
        _ attributes: [String: AppActorAttributeValue],
        allowReserved: Bool
    ) throws {
        guard !attributes.isEmpty else { return }
        for (key, value) in attributes {
            if allowReserved {
                try AppActorAttributeKey.validateReservedOrCustom(key)
            } else {
                try AppActorAttributeKey.validateCustom(key)
            }
            try AppActorAttributeKey.validateValue(value, key: key)
        }
    }

    private func validateAttribution(_ attribution: AppActorAttribution) throws {
        for (key, value) in attribution.metadata {
            try AppActorAttributeKey.validateCustom(key)
            try AppActorAttributeKey.validateValue(value, key: key)
        }
        if let provider = attribution.provider {
            try AppActorAttributeKey.validateAttributionString(provider, field: "provider", maxBytes: 64)
        } else {
            throw AppActorError.validationError("Attribution provider is required.")
        }
        let values: [(String, String?)] = [
            ("status", attribution.status),
            ("provider_name", attribution.providerName),
            ("campaign_id", attribution.campaignId),
            ("campaign_name", attribution.campaignName),
            ("ad_group_id", attribution.adGroupId),
            ("ad_group_name", attribution.adGroupName),
            ("ad_id", attribution.adId),
            ("ad_name", attribution.adName),
            ("creative_id", attribution.creativeId),
            ("creative_name", attribution.creativeName),
            ("keyword_id", attribution.keywordId),
            ("network", attribution.network),
            ("source", attribution.source),
            ("medium", attribution.medium),
            ("campaign", attribution.campaign),
            ("ad_group", attribution.adGroup),
            ("ad", attribution.ad),
            ("keyword", attribution.keyword),
            ("creative", attribution.creative),
            ("click_id", attribution.clickId),
            ("attributed_at", attribution.attributedAt),
        ]
        for (field, value) in values {
            try AppActorAttributeKey.validateAttributionString(value, field: field)
        }
    }

	private static var platformName: String {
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

    private static var osVersion: String {
        #if canImport(UIKit) && !os(watchOS)
        return UIDevice.current.systemVersion
        #else
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #endif
    }

    private static var deviceModelName: String? {
        #if canImport(UIKit) && !os(watchOS)
        return UIDevice.current.model
        #else
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var model = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0 else {
            return nil
        }
        let value = String(cString: model)
        return value.isEmpty ? nil : value
        #endif
    }

    private static var localeCountryCode: String? {
        normalizedCountryCode(Locale.current.region?.identifier)
    }

    private static func currentStorefrontCountryCode() async -> String? {
        if let storefront = await Storefront.current {
            return normalizedCountryCode(storefront.countryCode)
        }
        return nil
    }

    private static var attConsentStatus: String? {
        #if canImport(AppTrackingTransparency) && !os(watchOS)
        switch ATTrackingManager.trackingAuthorizationStatus {
        case .notDetermined:
            return "not_determined"
        case .restricted:
            return "restricted"
        case .denied:
            return "denied"
        case .authorized:
            return "authorized"
        @unknown default:
            return "unknown"
        }
        #else
        return nil
        #endif
    }

    private static func normalizedCountryCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil {
            return trimmed
        }

        let locale = Locale(identifier: "und_\(trimmed)")
        guard let region = locale.region?.identifier.uppercased(),
              region.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return region
    }
}

private extension AppActorAttributeKey {
	static func validateAttributionString(
		_ value: String?,
		field: String,
		maxBytes: Int = 1024
	) throws {
		guard let value else { return }
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard trimmed == value, !value.isEmpty else {
			throw AppActorError.validationError("Attribution field '\(field)' must not be empty or padded with whitespace")
		}
		guard value.utf8.count <= maxBytes else {
			throw AppActorError.validationError("Attribution field '\(field)' must be at most \(maxBytes) bytes")
		}
	}
}
