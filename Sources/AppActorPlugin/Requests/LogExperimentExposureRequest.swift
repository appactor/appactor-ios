import Foundation
import AppActor

struct LogExperimentExposureRequest: AppActorPluginRequest {
    static let method = "log_experiment_exposure"

    let experimentKey: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.logExperimentExposure(experimentKey)
        return .successVoid
    }
}
