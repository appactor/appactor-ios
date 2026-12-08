import Foundation

// MARK: - Experiment Evaluate & Exposure API DTOs

/// Server response from `POST /v1/experiments/evaluate`.
/// Decoded from the `data` envelope.
struct AppActorExperimentsEvaluateResponseDTO: Codable, Sendable {
    let assignments: [String: AppActorExperimentEvaluationEntryDTO]
}

/// One experiment entry inside `POST /v1/experiments/evaluate` `assignments` map.
struct AppActorExperimentEvaluationEntryDTO: Codable, Sendable {
    let inExperiment: Bool
    let reason: String?           // "not_targeted", "user_not_found"
    let experiment: ExperimentRef?
    let variant: VariantRef?
    let assignedAt: String?       // ISO 8601

    struct ExperimentRef: Codable, Sendable {
        let id: String
        let key: String
        let exposureMode: String?
        let shouldReportExposure: Bool?

        init(
            id: String,
            key: String,
            exposureMode: String? = nil,
            shouldReportExposure: Bool? = nil
        ) {
            self.id = id
            self.key = key
            self.exposureMode = exposureMode
            self.shouldReportExposure = shouldReportExposure
        }
    }

    struct VariantRef: Codable, Sendable {
        let id: String
        let key: String
        let valueType: String     // "string", "boolean", "number", "json"
        let payload: AppActorConfigValue
        let target: TargetRef?
        let isHoldout: Bool?

        init(
            id: String,
            key: String,
            valueType: String,
            payload: AppActorConfigValue,
            target: TargetRef? = nil,
            isHoldout: Bool? = nil
        ) {
            self.id = id
            self.key = key
            self.valueType = valueType
            self.payload = payload
            self.target = target
            self.isHoldout = isHoldout
        }
    }

    struct TargetRef: Codable, Sendable {
        let type: String
        let offeringId: String?
        let screenRevisionId: String?
        let remoteConfigValueId: String?

        init(
            type: String,
            offeringId: String? = nil,
            screenRevisionId: String? = nil,
            remoteConfigValueId: String? = nil
        ) {
            self.type = type
            self.offeringId = offeringId
            self.screenRevisionId = screenRevisionId
            self.remoteConfigValueId = remoteConfigValueId
        }
    }
}

/// Request body for `POST /v1/experiments/exposures?app_user_id=...`.
struct AppActorExperimentExposureRequestDTO: Encodable, Sendable {
    let experimentId: String
    let variantId: String
}

/// Server response data for `POST /v1/experiments/exposures`.
struct AppActorExperimentExposureResponseDTO: Decodable, Sendable {
    let accepted: Bool
}

// MARK: - Fetch Result

/// Result type for batch experiment evaluation POST.
enum AppActorExperimentsEvaluateFetchResult: Sendable {
    case success(AppActorExperimentsEvaluateResponseDTO, requestId: String?, signatureVerified: Bool)
}
