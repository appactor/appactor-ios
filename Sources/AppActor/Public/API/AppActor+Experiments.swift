import Foundation

// MARK: - Experiments (A/B Testing) Public API

extension AppActor {

    /// Resolves the user's standing in an experiment.
    ///
    /// Never `nil`: when the user is not in the experiment the result reports
    /// `isEnrolled == false`, `variantKey == nil`, and every typed getter returns its default.
    /// If enrolled with an explicit exposure requirement (`exposureMode == "explicit"`,
    /// `shouldReportExposure == true`, and not holdout), a deduplicated exposure event is
    /// reported asynchronously in the background.
    public func experiment(_ experimentKey: String) async throws -> AppActorExperiment {
        AppActorExperiment(
            experimentKey: experimentKey,
            assignment: try await getExperimentAssignment(experimentKey: experimentKey)
        )
    }

    /// Synchronously returns the cached experiment standing without making any network call.
    ///
    /// Populated immediately after ``AppActor/configure(apiKey:appUserId:options:)`` from disk
    /// cache and kept up to date by ``refreshExperiments()``, ``experiment(_:)``, and
    /// background bootstrap. Triggers deduplicated explicit exposure reporting when applicable.
    public nonisolated func cachedExperiment(_ experimentKey: String) -> AppActorExperiment {
        guard AppActorPaymentContext._lifecycle == .configured else {
            return AppActorExperiment(experimentKey: experimentKey, assignment: nil)
        }
        let assignment = AppActorPaymentContext._cachedExperiments[experimentKey]
        let expectedAppUserId = AppActorPaymentContext._storage?.currentAppUserId
        if let assignment, assignment.needsExplicitExposureReport {
            Task { @MainActor in
                await AppActor.shared.autoReportExposureIfNeeded(assignment, expectedAppUserId: expectedAppUserId)
            }
        }
        return AppActorExperiment(experimentKey: experimentKey, assignment: assignment)
    }

    /// Forces a fresh batch evaluation of all experiments (`POST /v1/experiments/evaluate`).
    ///
    /// Updates cached experiments and re-applies any offering target override onto ``cachedOfferings``
    /// without reporting exposures just for prefetching/refreshing.
    public func refreshExperiments() async throws {
        let assignments = try await guardedRead { appUserId in
            guard let manager = self.experimentManager, let appUserId else {
                throw AppActorError.notConfigured
            }
            let batch = try await manager.evaluateAll(
                appUserId: appUserId,
                appVersion: AppActorAutoDeviceInfo.appVersion,
                country: Self.experimentDeviceCountryCode,
                forceRefresh: true
            )
            return (batch, await manager.lastRequestId)
        } publish: { batch in
            self.paymentCachedExperiments = batch
        }
        await applyExperimentOverrideToCachedOfferings(using: assignments)
    }

    /// Explicitly logs an exposure event (`POST /v1/experiments/exposures`) for `experimentKey`.
    ///
    /// Deduplicated per assignment (won't post twice for the same enrollment) and skips holdouts
    /// or non-explicit experiments safely.
    public func logExperimentExposure(_ experimentKey: String) async throws {
        guard paymentLifecycle == .configured,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            throw AppActorError.notConfigured
        }
        try await manager.logExposure(
            experimentKey: experimentKey,
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode
        )
    }

    /// Fetches the raw assignment for the given key from batch evaluation (cached for 5 minutes).
    ///
    /// Prefer ``experiment(_:)`` or ``cachedExperiment(_:)``, which wrap this in a non-optional
    /// ``AppActorExperiment`` with typed accessors.
    public func getExperimentAssignment(
        experimentKey: String
    ) async throws -> AppActorExperimentAssignment? {
        let result: (assignment: AppActorExperimentAssignment?, batch: [String: AppActorExperimentAssignment], appUserId: String?) = try await guardedRead { appUserId in
            guard let manager = self.experimentManager, let appUserId else { throw AppActorError.notConfigured }
            let batch = try await manager.evaluateAll(
                appUserId: appUserId,
                appVersion: AppActorAutoDeviceInfo.appVersion,
                country: Self.experimentDeviceCountryCode
            )
            return ((batch[experimentKey], batch, appUserId), await manager.lastRequestId)
        } publish: { resolved in
            self.paymentCachedExperiments = resolved.batch
        }
        if let assignment = result.assignment {
            scheduleAutoExposureReportIfNeeded(assignment, expectedAppUserId: result.appUserId)
        }
        return result.assignment
    }

    // MARK: - Internal Integration Helpers

    /// Warm-loads cached experiment assignments from disk synchronously at configure time (zero network).
    func seedExperimentsFromCacheOnLaunch() async {
        guard paymentLifecycle == .configured,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return
        }
        if let batch = await manager.seedFromDiskCache(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode
        ), paymentStorage?.currentAppUserId == appUserId {
            self.paymentCachedExperiments = batch
        }
    }

    /// Resolves assignments for ``offerings()`` override while honoring the 5-minute experiment TTL
    /// and falling back safely to cached/disk assignments if evaluation fails transiently.
    func resolveAssignmentsForOfferingOverride() async -> [String: AppActorExperimentAssignment] {
        let session = sessionGeneration
        guard paymentLifecycle == .configured,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return [:]
        }
        if let evaluated = try? await manager.evaluateAll(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode
        ) {
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
                return [:]
            }
            self.paymentCachedExperiments = evaluated
            return evaluated
        }
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
            return [:]
        }
        if let cached = await manager.loadCachedBatch(
            appUserId: appUserId,
            appVersion: AppActorAutoDeviceInfo.appVersion,
            country: Self.experimentDeviceCountryCode
        ) {
            guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
                return [:]
            }
            self.paymentCachedExperiments = cached
            return cached
        }
        guard isSessionCurrent(session), paymentStorage?.currentAppUserId == appUserId else {
            return [:]
        }
        return paymentCachedExperiments
    }

    /// Applies any active offering target override from `assignments` onto `offerings`.
    /// Set `reportExposure` to `true` only from user-facing paywall/offerings reads; bootstrap
    /// and background refreshes must pass `false` so preloading does not inflate exposures.
    func applyingExperimentOfferingOverride(
        to offerings: AppActorOfferings,
        using assignments: [String: AppActorExperimentAssignment]? = nil,
        reportExposure: Bool = false,
        expectedAppUserId: String? = nil
    ) -> AppActorOfferings {
        let resolvedAssignments = assignments ?? paymentCachedExperiments
        guard let match = AppActorExperimentManager.resolvedOfferingOverride(in: resolvedAssignments),
              offerings.offering(id: match.offeringId) != nil else {
            return offerings
        }
        if reportExposure {
            scheduleAutoExposureReportIfNeeded(
                match.assignment,
                expectedAppUserId: expectedAppUserId ?? paymentStorage?.currentAppUserId
            )
        }
        return offerings.applyingExperimentOfferingOverride(targetOfferingId: match.offeringId)
    }

    func applyExperimentOverrideToCachedOfferings(using assignments: [String: AppActorExperimentAssignment]) async {
        let unmodifiedBase: AppActorOfferings?
        if let cachedBase = await offeringsManager?.cached {
            unmodifiedBase = cachedBase
        } else {
            unmodifiedBase = paymentContext.baseOfferings ?? paymentOfferings
        }
        guard let base = unmodifiedBase else { return }
        if paymentContext.baseOfferings == nil {
            paymentContext.baseOfferings = base
        }
        self.paymentOfferings = applyingExperimentOfferingOverride(to: base, using: assignments, reportExposure: false)
    }

    func autoReportExposureIfNeeded(
        _ assignment: AppActorExperimentAssignment,
        expectedAppUserId: String? = nil
    ) async {
        guard paymentLifecycle == .configured,
              assignment.needsExplicitExposureReport,
              let manager = experimentManager,
              let appUserId = paymentStorage?.currentAppUserId else {
            return
        }
        if let expectedAppUserId, appUserId != expectedAppUserId {
            return
        }
        _ = try? await manager.reportExposureIfNeeded(assignment: assignment, appUserId: appUserId)
    }

    private func scheduleAutoExposureReportIfNeeded(
        _ assignment: AppActorExperimentAssignment,
        expectedAppUserId: String?
    ) {
        guard assignment.needsExplicitExposureReport else { return }
        Task { @MainActor [weak self] in
            await self?.autoReportExposureIfNeeded(assignment, expectedAppUserId: expectedAppUserId)
        }
    }

    private static var experimentDeviceCountryCode: String? {
        Locale.current.region?.identifier
    }
}

// MARK: - Payment State Accessors (delegating to PaymentContext)

extension AppActor {
    var experimentManager: AppActorExperimentManager? {
        get { paymentContext.experimentManager }
        set { paymentContext.experimentManager = newValue }
    }

    var paymentCachedExperiments: [String: AppActorExperimentAssignment] {
        get { paymentContext.cachedExperiments }
        set {
            paymentContext.cachedExperiments = newValue
            AppActorPaymentContext._cachedExperiments = newValue
        }
    }

    /// Clears experiment caches on login/logout/reset to prevent cross-user leaks.
    func clearExperimentCaches() async {
        self.paymentCachedExperiments = [:]
        if let manager = experimentManager,
           let currentUserId = paymentStorage?.currentAppUserId {
            await manager.clearCache(appUserId: currentUserId)
        }
    }
}
