import Foundation

/// Manages the batch experiment pipeline:
/// `POST /v1/experiments/evaluate` → context-scoped memory & disk cache →
/// deduped `POST /v1/experiments/exposures` + offering override resolution.
///
/// Features:
/// - **Batch evaluation**: one `POST /v1/experiments/evaluate` resolves every experiment key for the current context.
/// - **Single-flight per context**: concurrent evaluations for the same targeting context coalesce into one request.
/// - **5-minute TTL + encrypted disk fallback**: serves offline assignments safely on network/5xx errors.
/// - **Deduped explicit exposures**: reports each non-holdout explicit assignment at most once per enrollment.
actor AppActorExperimentManager {

    // MARK: - Dependencies

    private let client: AppActorPaymentClientProtocol
    private let etagManager: AppActorETagManager
    private let storage: (any AppActorPaymentStorage)?
    private let apiKeyHash: String
    private let dateProvider: @Sendable () -> Date

    // MARK: - In-Memory State

    private struct CacheContext: Hashable, Sendable {
        let appUserId: String
        let appVersion: String?
        let country: String?
    }

    struct CachedBatch: Codable, Sendable {
        let assignments: [String: AppActorExperimentAssignment]
        let cachedAt: Date
    }

    private var cachedBatchesByContext: [CacheContext: CachedBatch] = [:]
    private var inFlightTasks: [CacheContext: Task<[String: AppActorExperimentAssignment], Error>] = [:]
    private var inFlightGenerations: [CacheContext: UInt64] = [:]
    private var nextInFlightGeneration: UInt64 = 0

    /// Per-user HMAC-signed sticky assignment tokens, isolated by `(apiKeyHash, appUserId)` on disk
    /// and protected by monotonic `stickyGenerations` to prevent stale in-flight overwrites.
    private var stickyTokensByUser: [String: String] = [:]
    private var stickyGenerationsByUser: [String: UInt64] = [:]
    private var globalStickyGeneration: UInt64 = 0

    /// Dedup ledger of already-reported exposures: `"\(appUserId):\(experimentId):\(variantId):\(assignedAt)"`.
    private var reportedExposureKeys: Set<String> = []
    private var inFlightExposureKeys: Set<String> = []
    private var didHydrateReportedExposures = false

    /// The last `request_id` from an experiment evaluation response.
    private(set) var lastRequestId: String?
    private var lastCacheContext: CacheContext?

    // MARK: - Constants

    static let cacheTTL: TimeInterval = 5 * 60 // 5 minutes
    private static let maxPersistedExposures = 200

    // MARK: - Init

    init(
        client: AppActorPaymentClientProtocol,
        etagManager: AppActorETagManager,
        storage: (any AppActorPaymentStorage)? = nil,
        apiKey: String = "",
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.etagManager = etagManager
        self.storage = storage
        self.apiKeyHash = AppActorCacheResource.apiKeyHash(apiKey)
        self.dateProvider = dateProvider
    }

    // MARK: - Batch Evaluation & Assignment Access

    /// Evaluates all assignable experiments for the given user & targeting context.
    ///
    /// Returns in-memory cache immediately if fresh (5m TTL) unless `forceRefresh` is `true`.
    /// Falls back to encrypted disk cache on network/5xx errors.
    @discardableResult
    func evaluateAll(
        appUserId: String,
        appVersion: String?,
        country: String?,
        forceRefresh: Bool = false
    ) async throws -> [String: AppActorExperimentAssignment] {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country)
        lastCacheContext = context

        if !forceRefresh,
           let cached = cachedBatchesByContext[context] {
            let age = dateProvider().timeIntervalSince(cached.cachedAt)
            if age >= -AppActorETagManager.maxClockBackwardDrift && age < Self.cacheTTL {
                return cached.assignments
            }
        }

        return try await fetchBatchCoalesced(context: context)
    }

    /// Resolves a single experiment assignment from the cached or freshly evaluated batch.
    func getAssignment(
        experimentKey: String,
        appUserId: String,
        appVersion: String?,
        country: String?
    ) async throws -> AppActorExperimentAssignment? {
        let assignments = try await evaluateAll(
            appUserId: appUserId,
            appVersion: appVersion,
            country: country,
            forceRefresh: false
        )
        return assignments[experimentKey]
    }

    /// Returns cached batch assignments from memory or disk without making any network call.
    func loadCachedBatch(
        appUserId: String,
        appVersion: String?,
        country: String?
    ) async -> [String: AppActorExperimentAssignment]? {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country)
        if let memory = cachedBatchesByContext[context] {
            lastCacheContext = context
            return memory.assignments
        }
        return await seedFromDiskCache(appUserId: appUserId, appVersion: appVersion, country: country)
    }

    /// Synchronously warms memory cache from disk (zero network calls) for `configure()` startup.
    @discardableResult
    func seedFromDiskCache(
        appUserId: String,
        appVersion: String?,
        country: String?
    ) async -> [String: AppActorExperimentAssignment]? {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country)
        guard let batch = await loadBatchFromDisk(context: context) else {
            return nil
        }
        if cachedBatchesByContext[context] == nil {
            cachedBatchesByContext[context] = batch
        }
        lastCacheContext = context
        return cachedBatchesByContext[context]?.assignments
    }

    /// Returns the in-memory cached assignment for `experimentKey`, or `nil` if unavailable.
    func cached(experimentKey: String) -> AppActorExperimentAssignment? {
        guard let lastCacheContext else { return nil }
        return cachedBatchesByContext[lastCacheContext]?.assignments[experimentKey]
    }

    /// Selects the winning non-holdout offering target override from a batch of assignments.
    ///
    /// Holdout enrollments are skipped so holdout users always retain the default offering.
    static func resolvedOfferingOverride(
        in assignments: [String: AppActorExperimentAssignment]
    ) -> (offeringId: String, assignment: AppActorExperimentAssignment)? {
        for key in assignments.keys.sorted() {
            guard let assignment = assignments[key],
                  !assignment.isHoldout,
                  case .offering(let offeringId) = assignment.target,
                  !offeringId.isEmpty else {
                continue
            }
            return (offeringId, assignment)
        }
        return nil
    }

    // MARK: - Exposure Reporting

    /// Reports an explicit exposure once per `(appUserId, experimentId, variantId, assignedAt)`.
    ///
    /// Skips holdout enrollments and experiments not requiring explicit exposure reporting.
    @discardableResult
    func reportExposureIfNeeded(
        assignment: AppActorExperimentAssignment,
        appUserId: String
    ) async throws -> Bool {
        guard assignment.needsExplicitExposureReport else { return false }
        hydrateReportedExposuresIfNeeded()

        let dedupKey = Self.exposureDedupKey(appUserId: appUserId, assignment: assignment)
        guard !reportedExposureKeys.contains(dedupKey),
              !inFlightExposureKeys.contains(dedupKey) else {
            return false
        }

        inFlightExposureKeys.insert(dedupKey)
        defer { inFlightExposureKeys.remove(dedupKey) }

        let stickySnapshot = captureStickyGeneration(for: appUserId)
        let stickyToken = await loadStickyToken(for: appUserId)

        let exposureResult = try await client.postExperimentExposure(
            appUserId: appUserId,
            request: AppActorExperimentExposureRequestDTO(
                experimentId: assignment.experimentId,
                variantId: assignment.variantId
            ),
            stickyToken: stickyToken
        )
        if let updatedSticky = exposureResult.stickyToken {
            await persistStickyTokenIfCurrent(
                updatedSticky,
                for: appUserId,
                expectedSnapshot: stickySnapshot,
                verified: exposureResult.signatureVerified
            )
        }
        markExposureReported(dedupKey)
        return exposureResult.accepted
    }

    // MARK: - Sticky Token Lifecycle

    /// Returns the validated sticky token for `appUserId` (memory first, then encrypted disk).
    /// Malformed, non-ASCII, or oversized (`> 4096` chars) stored entries are fail-open deleted.
    func stickyToken(for appUserId: String) async -> String? {
        await loadStickyToken(for: appUserId)
    }

    /// Persists a validated re-signed sticky token returned by `POST /v1/payment/login`
    /// under `targetAppUserId`, clearing any outgoing anonymous user's token.
    func adoptStickyToken(
        _ rawToken: String?,
        for targetAppUserId: String,
        clearingPrevious previousAppUserId: String? = nil,
        verified: Bool = true
    ) async {
        if let previousAppUserId, previousAppUserId != targetAppUserId {
            await clearStickyToken(for: previousAppUserId)
        }
        guard let sanitized = AppActorExperimentStickyToken.sanitize(rawToken) else {
            return
        }
        let snapshot = captureStickyGeneration(for: targetAppUserId)
        await persistStickyTokenIfCurrent(
            sanitized,
            for: targetAppUserId,
            expectedSnapshot: snapshot,
            verified: verified
        )
    }

    /// Clears the sticky token for `appUserId` (memory + encrypted disk) and bumps its generation
    /// so any stale in-flight request for this user cannot write it back.
    func clearStickyToken(for appUserId: String) async {
        bumpStickyGeneration(for: appUserId)
        stickyTokensByUser.removeValue(forKey: appUserId)
        await etagManager.clear(stickyResource(for: appUserId))
    }

    /// Clears all in-memory sticky tokens and bumps the global sticky generation (`reset()`).
    func clearAllStickyTokens() async {
        globalStickyGeneration &+= 1
        let users = Array(stickyTokensByUser.keys)
        stickyTokensByUser.removeAll()
        stickyGenerationsByUser.removeAll()
        for userId in users {
            await etagManager.clear(stickyResource(for: userId))
        }
    }

    // MARK: - Cache Invalidation

    /// Clears cached experiment assignments for `appUserId` (memory + encrypted disk).
    /// Set `clearStickyToken` to `true` on identity transitions (`logOut`, `logIn`, `reset`);
    /// keep `false` on same-user entitlement updates so enrolled experiments stay sticky.
    func clearCache(appUserId: String?, clearStickyToken: Bool = false) async {
        lastRequestId = nil
        guard let appUserId = AppActorPaymentValidation.nonBlankAppUserId(appUserId) else {
            for (_, task) in inFlightTasks {
                task.cancel()
            }
            inFlightTasks.removeAll()
            inFlightGenerations.removeAll()
            cachedBatchesByContext.removeAll()
            lastCacheContext = nil
            reportedExposureKeys.removeAll()
            inFlightExposureKeys.removeAll()
            didHydrateReportedExposures = false
            if clearStickyToken {
                await clearAllStickyTokens()
            }
            return
        }

        let taskContexts = inFlightTasks.keys.filter { $0.appUserId == appUserId }
        for context in taskContexts {
            inFlightTasks[context]?.cancel()
            inFlightTasks.removeValue(forKey: context)
            inFlightGenerations.removeValue(forKey: context)
        }
        cachedBatchesByContext = cachedBatchesByContext.filter { $0.key.appUserId != appUserId }
        if lastCacheContext?.appUserId == appUserId {
            lastCacheContext = nil
        }
        await etagManager.clearExperiments(appUserId: appUserId)
        if clearStickyToken {
            await self.clearStickyToken(for: appUserId)
        }
    }

    // MARK: - Single-Flight Batch Evaluation

    private func fetchBatchCoalesced(
        context: CacheContext
    ) async throws -> [String: AppActorExperimentAssignment] {
        if let existing = inFlightTasks[context] {
            return try await existing.value
        }

        nextInFlightGeneration &+= 1
        let generation = nextInFlightGeneration
        let task = Task<[String: AppActorExperimentAssignment], Error> { [weak self] in
            guard let self else { throw AppActorError.notConfigured }
            do {
                return try await self.executeEvaluate(context: context, generation: generation)
            } catch let error as AppActorError where error.isNetworkOrServerError {
                try await self.ensureFetchStillCurrent(context: context, generation: generation)
                if let batch = await self.loadBatchFromDisk(context: context) {
                    try await self.storeOfflineFallback(batch, context: context, generation: generation)
                    Log.sdk.debug("Network/5xx error — returning disk-cached experiment assignments (\(batch.assignments.count) key(s))")
                    return batch.assignments
                }
                throw error
            }
        }

        inFlightTasks[context] = task
        inFlightGenerations[context] = generation

        do {
            let result = try await task.value
            if inFlightGenerations[context] == generation {
                inFlightTasks.removeValue(forKey: context)
                inFlightGenerations.removeValue(forKey: context)
            }
            return result
        } catch {
            if inFlightGenerations[context] == generation {
                inFlightTasks.removeValue(forKey: context)
                inFlightGenerations.removeValue(forKey: context)
            }
            throw error
        }
    }

    private func executeEvaluate(
        context: CacheContext,
        generation: UInt64
    ) async throws -> [String: AppActorExperimentAssignment] {
        let stickySnapshot = captureStickyGeneration(for: context.appUserId)
        let incomingStickyToken = await loadStickyToken(for: context.appUserId)
        try ensureFetchStillCurrent(context: context, generation: generation)

        let result = try await client.evaluateExperiments(
            appUserId: context.appUserId,
            appVersion: context.appVersion,
            country: context.country,
            stickyToken: incomingStickyToken
        )
        try ensureFetchStillCurrent(context: context, generation: generation)

        guard case .success(let dto, let requestId, let signatureVerified, let responseStickyToken) = result else {
            return [:]
        }
        lastRequestId = requestId

        if let effectiveSticky = AppActorExperimentStickyToken.sanitize(responseStickyToken)
            ?? AppActorExperimentStickyToken.sanitize(dto.stickyToken) {
            await persistStickyTokenIfCurrent(
                effectiveSticky,
                for: context.appUserId,
                expectedSnapshot: stickySnapshot,
                verified: signatureVerified
            )
            try ensureFetchStillCurrent(context: context, generation: generation)
        }

        var mapped: [String: AppActorExperimentAssignment] = [:]
        mapped.reserveCapacity(dto.assignments.count)

        for (lookupKey, entry) in dto.assignments {
            guard entry.inExperiment,
                  let experiment = entry.experiment,
                  let variant = entry.variant,
                  let assignedAt = entry.assignedAt else {
                continue
            }
            let assignment = AppActorExperimentAssignment(
                experimentId: experiment.id,
                experimentKey: experiment.key,
                variantId: variant.id,
                variantKey: variant.key,
                payload: variant.payload,
                valueType: AppActorConfigValueType(rawValue: variant.valueType) ?? .string,
                assignedAt: assignedAt,
                target: AppActorExperimentTarget(dto: variant.target),
                isHoldout: variant.isHoldout ?? false,
                exposureMode: experiment.exposureMode,
                shouldReportExposure: experiment.shouldReportExposure ?? false
            )
            mapped[lookupKey] = assignment
        }

        let batch = CachedBatch(assignments: mapped, cachedAt: dateProvider())
        try await storeBatch(batch, context: context, verified: signatureVerified, generation: generation)
        Log.sdk.info("Evaluated \(dto.assignments.count) experiment(s); enrolled in \(mapped.count)")
        return mapped
    }

    // MARK: - Disk Persistence

    private func storeBatch(
        _ batch: CachedBatch,
        context: CacheContext,
        verified: Bool,
        generation: UInt64
    ) async throws {
        try ensureFetchStillCurrent(context: context, generation: generation)
        cachedBatchesByContext[context] = batch
        let res = resource(for: context)
        await etagManager.storeFresh(batch, for: res, eTag: nil, verified: verified)
        do {
            try ensureFetchStillCurrent(context: context, generation: generation)
        } catch {
            cachedBatchesByContext.removeValue(forKey: context)
            await etagManager.clear(res)
            throw error
        }
        lastCacheContext = context
    }

    private func storeOfflineFallback(
        _ batch: CachedBatch,
        context: CacheContext,
        generation: UInt64
    ) throws {
        try ensureFetchStillCurrent(context: context, generation: generation)
        cachedBatchesByContext[context] = batch
        lastCacheContext = context
    }

    private func loadBatchFromDisk(context: CacheContext) async -> CachedBatch? {
        guard let entry = await etagManager.cached(CachedBatch.self, for: resource(for: context)) else {
            return nil
        }
        return entry.value
    }

    // MARK: - Exposure Dedup Storage Helpers

    private static func exposureDedupKey(appUserId: String, assignment: AppActorExperimentAssignment) -> String {
        "\(appUserId):\(assignment.experimentId):\(assignment.variantId):\(assignment.assignedAt)"
    }

    private func hydrateReportedExposuresIfNeeded() {
        guard !didHydrateReportedExposures else { return }
        didHydrateReportedExposures = true
        guard let raw = storage?.string(forKey: AppActorPaymentStorageKey.reportedExperimentExposures),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        reportedExposureKeys.formUnion(decoded)
    }

    private func markExposureReported(_ key: String) {
        reportedExposureKeys.insert(key)
        guard let storage else { return }
        var ordered = (storage.string(forKey: AppActorPaymentStorageKey.reportedExperimentExposures)
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }) ?? []
        if !ordered.contains(key) {
            ordered.append(key)
        }
        if ordered.count > Self.maxPersistedExposures {
            ordered.removeFirst(ordered.count - Self.maxPersistedExposures)
        }
        if let encoded = try? JSONEncoder().encode(ordered),
           let raw = String(data: encoded, encoding: .utf8) {
            storage.set(raw, forKey: AppActorPaymentStorageKey.reportedExperimentExposures)
        }
    }

    // MARK: - Context Helpers

    private func normalizedContext(appUserId: String, appVersion: String?, country: String?) -> CacheContext {
        CacheContext(
            appUserId: appUserId,
            appVersion: normalizedOptional(appVersion),
            country: normalizedOptional(country)?.uppercased()
        )
    }

    private func normalizedOptional(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private func resource(for context: CacheContext) -> AppActorCacheResource {
        .experimentsContext(appUserId: context.appUserId, appVersion: context.appVersion, country: context.country)
    }

    private func stickyResource(for appUserId: String) -> AppActorCacheResource {
        .experimentSticky(apiKeyHash: apiKeyHash, appUserId: appUserId)
    }

    private struct StickyGenerationSnapshot: Equatable {
        let global: UInt64
        let user: UInt64
    }

    private func captureStickyGeneration(for appUserId: String) -> StickyGenerationSnapshot {
        StickyGenerationSnapshot(
            global: globalStickyGeneration,
            user: stickyGenerationsByUser[appUserId] ?? 0
        )
    }

    private func isStickyGenerationCurrent(_ snapshot: StickyGenerationSnapshot, for appUserId: String) -> Bool {
        globalStickyGeneration == snapshot.global && (stickyGenerationsByUser[appUserId] ?? 0) == snapshot.user
    }

    private func bumpStickyGeneration(for appUserId: String) {
        stickyGenerationsByUser[appUserId] = (stickyGenerationsByUser[appUserId] ?? 0) &+ 1
    }

    private func loadStickyToken(for appUserId: String) async -> String? {
        if let cached = stickyTokensByUser[appUserId] {
            if let valid = AppActorExperimentStickyToken.sanitize(cached) {
                return valid
            }
            // Fail-open delete malformed/oversized in-memory + disk token.
            stickyTokensByUser.removeValue(forKey: appUserId)
            await etagManager.clear(stickyResource(for: appUserId))
            return nil
        }
        let snapshot = captureStickyGeneration(for: appUserId)
        let res = stickyResource(for: appUserId)
        guard let entry = await etagManager.cached(String.self, for: res, clearOnDecodeFailure: true) else {
            return nil
        }
        guard isStickyGenerationCurrent(snapshot, for: appUserId) else {
            return nil
        }
        guard let valid = AppActorExperimentStickyToken.sanitize(entry.value) else {
            // Fail-open delete malformed, non-ASCII, or >4096 stored token.
            await etagManager.clear(res)
            return nil
        }
        stickyTokensByUser[appUserId] = valid
        return valid
    }

    private func persistStickyTokenIfCurrent(
        _ rawToken: String,
        for appUserId: String,
        expectedSnapshot: StickyGenerationSnapshot,
        verified: Bool
    ) async {
        guard let valid = AppActorExperimentStickyToken.sanitize(rawToken) else {
            return
        }
        guard isStickyGenerationCurrent(expectedSnapshot, for: appUserId) else {
            return
        }
        let res = stickyResource(for: appUserId)
        stickyTokensByUser[appUserId] = valid
        await etagManager.storeFresh(valid, for: res, eTag: nil, verified: verified)
        if !isStickyGenerationCurrent(expectedSnapshot, for: appUserId) {
            if stickyTokensByUser[appUserId] == valid {
                stickyTokensByUser.removeValue(forKey: appUserId)
            }
            await etagManager.clear(res)
        }
    }

    private func ensureFetchStillCurrent(context: CacheContext, generation: UInt64) throws {
        try Task.checkCancellation()
        guard inFlightGenerations[context] == generation else {
            throw CancellationError()
        }
    }
}
