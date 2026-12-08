import Foundation
import AppActor

struct GetCachedExperimentRequest: AppActorPluginRequest {
    static let method = "get_cached_experiment_assignment"

    let experimentKey: String

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        let experiment = AppActor.shared.cachedExperiment(experimentKey)
        if let assignment = experiment.assignment {
            return .encoding(PluginExperimentAssignment(from: assignment))
        } else {
            return .success(AppActorPluginResult.nullData)
        }
    }
}
