import Foundation

// MARK: - ASA Attribution

/// POST /v1/asa/attribution — request body
struct AppActorASAAttributionRequest: Encodable, Sendable {
    let userId: String
    let attributionToken: String
    let osVersion: String?
    let appVersion: String?
    let libVersion: String?
    let firstInstallOnDevice: Bool?
    let firstInstallOnAccount: Bool?
    let installDate: String?
}

/// POST /v1/asa/attribution — response body `{ status, attribution }`
struct AppActorASAAttributionResponseDTO: Decodable, Sendable {
    let status: String
    let attribution: AppActorASAAttributionResultDTO
}

/// Attribution result within the response.
struct AppActorASAAttributionResultDTO: Decodable, Sendable {
    let attributionStatus: String
    let appleOrgId: Int?
    let campaignId: Int?
    let campaignName: String?
    let adGroupId: Int?
    let adGroupName: String?
    let keywordId: Int?
    let keywordName: String?
    let creativeSetId: Int?
    let conversionType: String?
    let claimType: String?
    let region: String?
    let supplyPlacement: String?
}

/// Internal attribution result.
struct AppActorASAAttributionResult: Sendable {
    let attributionStatus: AppActorASAAttributionStatus
    let appleOrgId: Int?
    let campaignId: Int?
    let campaignName: String?
    let adGroupId: Int?
    let adGroupName: String?
    let keywordId: Int?
    let keywordName: String?
    let creativeSetId: Int?
    let conversionType: String?
    let claimType: String?
    let region: String?
    let supplyPlacement: String?

    init(dto: AppActorASAAttributionResultDTO) {
        self.attributionStatus = AppActorASAAttributionStatus(rawValue: dto.attributionStatus) ?? .error
        self.appleOrgId = dto.appleOrgId
        self.campaignId = dto.campaignId
        self.campaignName = dto.campaignName
        self.adGroupId = dto.adGroupId
        self.adGroupName = dto.adGroupName
        self.keywordId = dto.keywordId
        self.keywordName = dto.keywordName
        self.creativeSetId = dto.creativeSetId
        self.conversionType = dto.conversionType
        self.claimType = dto.claimType
        self.region = dto.region
        self.supplyPlacement = dto.supplyPlacement
    }
}

/// Attribution status enum matching backend's `"attributed" | "organic" | "error" | "unresolved"`.
enum AppActorASAAttributionStatus: String, Sendable {
    case attributed
    case organic
    case unresolved
    case error
}
