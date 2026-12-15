import Foundation
import StoreKit
import CryptoKit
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

    /// Updates only the supplied DMA and IAB TCF signals. Omitted fields are unchanged.
    public func setAdConsent(
        adUserData: Bool? = nil,
        adPersonalization: Bool? = nil,
        tcString: String? = nil
    ) async throws {
        var attributes: [String: AppActorAttributeValue] = [:]
        if let adUserData { attributes[AppActorAttributeKey.adUserData] = .bool(adUserData) }
        if let adPersonalization { attributes[AppActorAttributeKey.adPersonalization] = .bool(adPersonalization) }
        if let tcString {
            // Also reject JavaScript's BOM, zero-width space and Kotlin's ASCII separators.
            let whitespace = CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "\u{FEFF}\u{200B}\u{1C}\u{1D}\u{1E}\u{1F}"))
            guard !tcString.isEmpty, tcString.rangeOfCharacter(from: whitespace) == nil else {
                throw AppActorError.validationError("TC string must be nonempty and contain no whitespace")
            }
            attributes[AppActorAttributeKey.tcString] = .string(tcString)
        }
        guard !attributes.isEmpty else { return }
        try validateAttributes(attributes, allowReserved: true)
        try await enqueueAttributes(attributes)
    }

    /// Reads the CMP's current TC string once, only on explicit request. Missing or
    /// malformed values leave the user's existing consent unchanged.
    public func collectIabTcfConsent() async throws {
        let defaults = UserDefaults.standard
        let key = "IABTCF_TCString"
        // string(forKey:) may convert a numeric preference to text.
        guard let value = defaults.object(forKey: key) as? String,
              value.utf8.count <= 1024,
              value.wholeMatch(of: #/[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*/#) != nil else { return }
        try await setAdConsent(tcString: value)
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
    /// On iOS this may send `$idfv` and, with existing ATT authorization and
    /// host-linked AdSupport, `$idfa`. This never requests permission.
    /// The host app remains responsible for
    /// its App Store privacy disclosure when it opts in to identifier collection.
    public func collectDeviceIdentifiers() async throws {
        let target = try attributesAppUserId()
        try await collectSystemProfileContext(includeDeviceIdentifiers: true, targetAppUserId: target)
    }

    func collectAutomaticProfileContext() async throws {
        try await collectSystemProfileContext(includeDeviceIdentifiers: false)
    }

    func collectAutomaticProfileContextIfCurrent(appUserId: String) async throws {
        try await collectSystemProfileContext(
            includeDeviceIdentifiers: false,
            targetAppUserId: appUserId
        )
    }

    private func collectSystemProfileContext(
        includeDeviceIdentifiers: Bool,
        targetAppUserId: String? = nil
    ) async throws {
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        let effectiveAppUserId = try targetAppUserId ?? attributesAppUserId()
        func isCurrent() -> Bool {
            isSessionCurrent(session) && paymentContext.identityGeneration == identity &&
                paymentStorage?.currentAppUserId == effectiveAppUserId
        }
        guard isCurrent() else { return }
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
        attributes[AppActorAttributeKey.locale] = .string(Self.normalizedLocale(Locale.current.identifier))
        if let build = Self.systemString("kern.osversion"), build.utf16.count <= 64 {
            attributes[AppActorAttributeKey.osBuild] = .string(build)
        }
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
           !appBuild.isEmpty, appBuild.utf16.count <= 64 {
            attributes[AppActorAttributeKey.appBuild] = .string(appBuild)
        }
        if let deviceModel = Self.deviceModelName, !deviceModel.isEmpty, deviceModel.utf16.count <= 120 {
            attributes[AppActorAttributeKey.deviceModel] = .string(deviceModel)
        }
        if let localeCountry = Self.localeCountryCode {
            attributes[AppActorAttributeKey.localeCountry] = .string(localeCountry)
        }
        if let storefrontCountry = await paymentContext.storefrontCountryProvider() {
            attributes[AppActorAttributeKey.storefrontCountry] = .string(storefrontCountry)
        }
        try Task.checkCancellation()
        guard isCurrent() else { return }
        let consent = customerAttributesManager.trackingStatus()
        if let idfa = Self.authorizedIDFA(optedIn: includeDeviceIdentifiers, consent: consent, read: Self.readIDFA) {
            attributes[AppActorAttributeKey.idfa] = .string(idfa)
        }
        if let attConsentStatus = consent {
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

        // Keep explicit and automatic payloads separate. Only the former can include device IDs.
        let fingerprint = Self.profileContextFingerprint(attributes)
        let deviceKey = AppActorPaymentStorageKey.deviceIdentifiersFingerprintPrefix + effectiveAppUserId
        let automaticFingerprint = includeDeviceIdentifiers
            ? Self.profileContextFingerprint(attributes.filter {
                $0.key != AppActorAttributeKey.idfa && $0.key != AppActorAttributeKey.idfv
            })
            : fingerprint
        if paymentStorage?.automaticProfileContextFingerprint(appUserId: effectiveAppUserId) == automaticFingerprint,
           !includeDeviceIdentifiers || paymentStorage?.string(forKey: deviceKey) == fingerprint {
            return
        }

        guard isCurrent() else { return }
        try customerAttributesManager.enqueueAttributes(
            appUserId: effectiveAppUserId,
            attributes: attributes
        )
        try await flushIfConfigured(appUserId: effectiveAppUserId)

        // Persist the fingerprint only once the bucket is actually delivered (queue drained),
        // not merely "flush didn't throw" — `flush` swallows transient errors and leaves the
        // bucket queued, so a transient failure must re-send on the next launch.
        try Task.checkCancellation()
        guard isCurrent(), customerAttributesManager.trackingStatus() == consent else { return }
        if customerAttributesManager.pendingBucket(appUserId: effectiveAppUserId)?.isEmpty ?? true {
            paymentStorage?.setAutomaticProfileContextFingerprint(automaticFingerprint, appUserId: effectiveAppUserId)
            if includeDeviceIdentifiers { paymentStorage?.set(fingerprint, forKey: deviceKey) }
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

        let isIDFA = TrackingAuthorization.isIDFA(key)
        if isIDFA {
            guard customerAttributesManager.trackingStatus() == "authorized", TrackingAuthorization.validIDFA(value) else { return }
        }
        let appUserId = try attributesAppUserId()
        try customerAttributesManager.enqueueIntegrationIdentifier(
            appUserId: appUserId,
            key: key,
            value: value,
            includeAuthorizedConsent: isIDFA
        )
        if isIDFA {
            paymentStorage?.setAutomaticProfileContextFingerprint(nil, appUserId: appUserId)
        }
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

    /// Collects only supported click IDs and campaign fields from an incoming link.
    public func collectAttributionFromUrl(_ url: String) async throws {
        guard let link = AttributionURL(url) else { return }
        try validateAttribution(link.attribution)
        let user = try attributesAppUserId()
        try customerAttributesManager.enqueueAttribution(
            appUserId: user, attribution: link.attribution, identifiers: link.identifiers
        )
        try await flushIfConfigured(appUserId: user)
    }

    public func collectAttributionFromUrl(_ url: URL) async throws {
        try await collectAttributionFromUrl(url.absoluteString)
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
        guard let provider = attribution.provider else {
            throw AppActorError.validationError("Attribution provider is required.")
        }
        // The parser uses network, then provider, when source is absent. JavaScript
        // measures all normalized string fields in UTF-16 code units.
        let values: [(String, String?, Int)] = [
            ("provider", provider, attribution.source == nil && (attribution.network ?? provider) == provider ? 64 : 120),
            ("status", attribution.status, 64),
            ("provider_name", attribution.providerName, 120),
            ("campaign_id", attribution.campaignId, 120),
            ("campaign_name", attribution.campaignName, 255),
            ("ad_group_id", attribution.adGroupId, 120),
            ("ad_group_name", attribution.adGroupName, 255),
            ("ad_id", attribution.adId, 120),
            ("ad_name", attribution.adName, 255),
            ("creative_id", attribution.creativeId, 120),
            ("creative_name", attribution.creativeName, 255),
            ("keyword_id", attribution.keywordId, 120),
            ("network", attribution.network, attribution.source == nil ? 64 : 120),
            ("source", attribution.source, 64),
            ("campaign", attribution.campaign, 255),
            ("ad_group", attribution.adGroup, 255),
            ("ad", attribution.ad, 255),
            ("keyword", attribution.keyword, 255),
            ("creative", attribution.creative, 255),
            ("click_id", attribution.clickId, 255),
            // Retained in the SDK parser's raw payload only.
            ("medium", attribution.medium, 512),
            ("attributed_at", attribution.attributedAt, 512),
        ]
        for (field, value, limit) in values {
            try AppActorAttributeKey.validateAttributionString(value, field: field, limit: limit)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let request = AppActorUpdateAttributionRequest(attribution: attribution)
        guard try encoder.encode(request).count <= 16 * 1024 else {
            throw AppActorError.validationError("Attribution request must be at most 16384 bytes")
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

    static func normalizedLocale(_ identifier: String) -> String {
        let base = identifier.prefix { $0 != "@" }
        if !base.isEmpty, base.utf16.count <= 32 { return String(base) }
        // Keep complete subtags when dropping long extensions.
        let prefix = base.prefix(32)
        if let separator = prefix.lastIndex(where: { $0 == "-" || $0 == "_" }), separator != prefix.startIndex {
            return String(prefix[..<separator])
        }
        return "und"
    }

    static var deviceModelName: String? {
        #if targetEnvironment(simulator) && canImport(UIKit) && !os(watchOS)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !model.isEmpty {
            return model
        }
        return UIDevice.current.model
        #elseif canImport(UIKit) && !os(watchOS)
        return systemString("hw.machine") ?? UIDevice.current.model
        #else
        return systemString("hw.model")
        #endif
    }

    static func systemString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }

    private static var localeCountryCode: String? {
        normalizedCountryCode(Locale.current.region?.identifier)
    }

    static func currentStorefrontCountryCode() async -> String? {
        if let storefront = await Storefront.current {
            return normalizedCountryCode(storefront.countryCode)
        }
        return nil
    }

    static func authorizedIDFA(optedIn: Bool, consent: String?, read: () -> UUID?) -> String? {
        guard optedIn, consent == "authorized", let uuid = read(),
              TrackingAuthorization.validIDFA(uuid.uuidString) else { return nil }
        return uuid.uuidString
    }

    // Only use AdSupport when loaded by the host. No autolink or ATT prompt.
    private static func readIDFA() -> UUID? {
        #if os(iOS)
        let shared = NSSelectorFromString("sharedManager")
        let identifier = NSSelectorFromString("advertisingIdentifier")
        guard let type = NSClassFromString("ASIdentifierManager") as? NSObject.Type,
              type.responds(to: shared),
              let manager = type.perform(shared)?.takeUnretainedValue() as? NSObject,
              manager.responds(to: identifier) else { return nil }
        return manager.perform(identifier)?.takeUnretainedValue() as? UUID
        #else
        return nil
        #endif
    }

    static var attConsentStatus: String? { TrackingAuthorization.status }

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
		limit: Int
	) throws {
		guard let value else { return }
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard trimmed == value, !value.isEmpty else {
			throw AppActorError.validationError("Attribution field '\(field)' must not be empty or padded with whitespace")
		}
		guard value.utf16.count <= limit else {
			throw AppActorError.validationError("Attribution field '\(field)' must be at most \(limit) UTF-16 code units")
		}
	}
}
