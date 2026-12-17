import Foundation

// MARK: - Request Bodies

/// POST /v1/payment/login
struct AppActorLoginRequest: Encodable {
    let currentAppUserId: String
    let newAppUserId: String
}

// MARK: - Login Result

/// Result type for `POST /v1/payment/login`.
///
/// Login now returns the same flat format as identify:
/// `{ requestDate, requestDateMs, requestId, appUserId, serverUserId, customer }`.
struct AppActorLoginResult: Sendable {
    let appUserId: String
    let customerInfo: AppActorCustomerInfo
    let customerETag: String?
    let requestId: String?
    let signatureVerified: Bool
    let experimentStickyToken: String?
    let stickyAction: AppActorExperimentStickyAction?

    init(
        appUserId: String,
        customerInfo: AppActorCustomerInfo,
        customerETag: String?,
        requestId: String?,
        signatureVerified: Bool,
        experimentStickyToken: String? = nil,
        stickyAction: AppActorExperimentStickyAction? = nil
    ) {
        self.appUserId = appUserId
        self.customerInfo = customerInfo
        self.customerETag = customerETag
        self.requestId = requestId
        self.signatureVerified = signatureVerified
        self.experimentStickyToken = experimentStickyToken
        self.stickyAction = stickyAction
    }
}

/// Flat response DTO for `POST /v1/payment/login`.
struct AppActorLoginResponseDTO: Decodable, Sendable {
    let requestDate: String?
    let requestDateMs: Int64?
    let requestId: String?
    let appUserId: String
    let customer: AppActorCustomerDTO

    private enum CodingKeys: String, CodingKey {
        case requestDate, requestDateMs, requestId, appUserId, serverUserId, customer, data
    }

    private enum DataCodingKeys: String, CodingKey {
        case requestDate, requestDateMs, requestId, appUserId, serverUserId, customer, user
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let appUserId = try? container.decode(String.self, forKey: .appUserId),
           let customer = try? container.decode(AppActorCustomerDTO.self, forKey: .customer) {
            self.requestDate = try? container.decodeIfPresent(String.self, forKey: .requestDate)
            self.requestDateMs = try? container.decodeIfPresent(Int64.self, forKey: .requestDateMs)
            self.requestId = try? container.decodeIfPresent(String.self, forKey: .requestId)
            self.appUserId = appUserId
            self.customer = customer
            return
        }

        let data = try container.nestedContainer(keyedBy: DataCodingKeys.self, forKey: .data)
        if let appUserId = try? data.decode(String.self, forKey: .appUserId),
           let customer = try? data.decode(AppActorCustomerDTO.self, forKey: .customer) {
            self.requestDate = (try? container.decodeIfPresent(String.self, forKey: .requestDate))
                ?? (try? data.decodeIfPresent(String.self, forKey: .requestDate))
            self.requestDateMs = (try? container.decodeIfPresent(Int64.self, forKey: .requestDateMs))
                ?? (try? data.decodeIfPresent(Int64.self, forKey: .requestDateMs))
            self.requestId = (try? container.decodeIfPresent(String.self, forKey: .requestId))
                ?? (try? data.decodeIfPresent(String.self, forKey: .requestId))
            self.appUserId = appUserId
            self.customer = customer
            return
        }

        let user = try data.decode(AppActorPaymentUserDTO.self, forKey: .user)
        self.requestDate = (try? container.decodeIfPresent(String.self, forKey: .requestDate))
            ?? (try? data.decodeIfPresent(String.self, forKey: .requestDate))
        self.requestDateMs = (try? container.decodeIfPresent(Int64.self, forKey: .requestDateMs))
            ?? (try? data.decodeIfPresent(Int64.self, forKey: .requestDateMs))
        self.requestId = (try? container.decodeIfPresent(String.self, forKey: .requestId))
            ?? (try? data.decodeIfPresent(String.self, forKey: .requestId))
        self.appUserId = user.appUserId
        self.customer = user.customerDTO
    }
}

private struct AppActorPaymentUserDTO: Decodable, Sendable {
    let appUserId: String
    let entitlements: [String: AppActorEntitlementDTO]?
    let subscriptions: [String: AppActorSubscriptionDTO]?
    let nonSubscriptions: [String: [AppActorNonSubscriptionDTO]]?
    let tokenBalance: AppActorTokenBalanceDTO?
    let firstSeenAt: String?
    let lastSeenAt: String?

    var customerDTO: AppActorCustomerDTO {
        AppActorCustomerDTO(
            entitlements: entitlements,
            subscriptions: subscriptions,
            nonSubscriptions: nonSubscriptions,
            managementUrl: nil,
            tokenBalance: tokenBalance,
            firstSeen: firstSeenAt,
            lastSeen: lastSeenAt
        )
    }
}

// MARK: - Response Envelope

/// Success envelope: `{ "data": T, "requestId": "..." }`
struct AppActorPaymentResponse<T: Decodable>: Decodable {
    let requestDate: String?
    let snapshotDate: String?
    let data: T
    let requestId: String?
}

/// Error envelope: `{ "error": { "code": ..., "message": ..., "details": ... }, "requestId": "..." }`
struct AppActorErrorResponse: Decodable {
    let error: ErrorPayload
    let requestId: String?

    private enum CodingKeys: String, CodingKey {
        case error
        case requestId
        case retryAfterSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let topLevelRetryAfter = try container.decodeIfPresent(Double.self, forKey: .retryAfterSeconds)
        let decodedError = try container.decode(ErrorPayload.self, forKey: .error)
        if decodedError.retryAfterSeconds == nil, let topLevelRetryAfter {
            self.error = ErrorPayload(
                code: decodedError.code,
                message: decodedError.message,
                details: decodedError.details,
                scope: decodedError.scope,
                retryAfterSeconds: topLevelRetryAfter
            )
        } else {
            self.error = decodedError
        }
        self.requestId = try container.decodeIfPresent(String.self, forKey: .requestId)
    }

    struct ErrorPayload: Decodable {
        let code: String?
        let message: String?
        let details: String?
        /// Which rate-limit layer triggered the error (e.g. "ip", "app", "route").
        let scope: String?
        /// Server-suggested retry delay in seconds.
        let retryAfterSeconds: Double?
    }
}

// MARK: - Validation

enum AppActorPaymentValidation {

    /// Validates an appUserId by the server's rules. The server rejects every request made with
    /// an ID that fails them, receipts included, so a purchase by that user would be finished
    /// on the device and never recorded.
    static func validateAppUserId(_ id: String) throws {
        let trimmed = id.trimmingCharacters(in: serverTrimmedCharacters)
        guard !trimmed.isEmpty else {
            throw AppActorError.validationError("appUserId must not be empty")
        }
        // The server counts UTF-16 code units, as JavaScript does.
        guard id.utf16.count <= 255 else {
            throw AppActorError.validationError("appUserId must be at most 255 characters")
        }
        guard !id.unicodeScalars.contains("/") else {
            throw AppActorError.validationError("appUserId must not contain '/'")
        }
        guard !id.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw AppActorError.validationError("appUserId must not contain control characters")
        }
        guard !trimmed.lowercased().hasPrefix("appactor-deleted-") else {
            throw AppActorError.validationError("appUserId uses a reserved deletion prefix")
        }
        guard !isPlaceholderAppUserId(id) else {
            throw AppActorError.validationError("appUserId '\(trimmed)' is reserved")
        }
    }

    /// A "no user" stand-in such as "null", "guest" or "0": one of the server's reserved IDs.
    static func isPlaceholderAppUserId(_ id: String) -> Bool {
        blockedAppUserIds.contains(id.trimmingCharacters(in: serverTrimmedCharacters).lowercased())
    }

    static func isValidAppUserId(_ id: String) -> Bool {
        (try? validateAppUserId(id)) != nil
    }

    /// Whether `id` is empty once trimmed the way the server trims it. A blank ID passed to
    /// `configure` means none.
    static func isBlank(_ id: String) -> Bool {
        id.trimmingCharacters(in: serverTrimmedCharacters).isEmpty
    }

    /// `id` as given, or nil if it is blank. Never trimmed: the SDK stores and posts the ID
    /// verbatim, so a trimmed copy would name another user.
    static func nonBlankAppUserId(_ id: String?) -> String? {
        id.flatMap { isBlank($0) ? nil : $0 }
    }

    /// The server's `BLOCKED_USER_IDS`, compared lowercased after trimming.
    private static let blockedAppUserIds: Set<String> = [
        "null", "(null)", "anonymous", "guest", "-1", "0", "none", "nil", "nan", "no_user",
        "undefined", "unknown", "unidentified", "[]", "{}", "[object object]",
    ]

    /// What JavaScript's `String.prototype.trim()` removes, which the server trims with:
    /// space separators, tab, the line terminators and U+FEFF. Unlike `.whitespacesAndNewlines`
    /// it keeps U+0085.
    static let serverTrimmedCharacters: CharacterSet = {
        var set = CharacterSet.whitespaces
        set.insert(charactersIn: "\n\u{0B}\u{0C}\r\u{2028}\u{2029}\u{FEFF}")
        return set
    }()
}
