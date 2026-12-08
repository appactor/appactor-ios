import Foundation
import AppActor

struct RefreshExperimentsRequest: AppActorPluginRequest {
    static let method = "refresh_experiments"

    @MainActor
    func execute() async throws -> AppActorPluginResult {
        try await AppActor.shared.refreshExperiments()
        return .successVoid
    }
}
