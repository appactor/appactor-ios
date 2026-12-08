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
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.etagManager = etagManager
        self.storage = storage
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

    /// Explicitly logs an exposure for `experimentKey` when enrolled in a non-holdout explicit experiment.
    func logExposure(
        experimentKey: String,
        appUserId: String,
        appVersion: String?,
        country: String?
    ) async throws {
        let batch: [String: AppActorExperimentAssignment]
        if let cached = await loadCachedBatch(appUserId: appUserId, appVersion: appVersion, country: country) {
            batch = cached
        } else {
            batch = try await evaluateAll(appUserId: appUserId, appVersion: appVersion, country: country)
        }

        guard let assignment = batch[experimentKey],
              assignment.needsExplicitExposureReport else {
            return
        }

        _ = try await reportExposureIfNeeded(assignment: assignment, appUserId: appUserId)
    }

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

        let accepted = try await client.postExperimentExposure(
            appUserId: appUserId,
            request: AppActorExperimentExposureRequestDTO(
                experimentId: assignment.experimentId,
                variantId: assignment.variantId
            )
        )
        markExposureReported(dedupKey)
        return accepted
    }

    // MARK: - Cache Invalidation

    /// Clears cached experiment assignments for `appUserId` (memory + encrypted disk).
    func clearCache(appUserId: String?) async {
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
    }

    func clearCache() async {
        await clearCache(appUserId: lastCacheContext?.appUserId)
    }

    /// Removes a specific experiment assignment from in-memory & disk batches across contexts.
    func clearCache(experimentKey: String) async {
        let contexts = Array(cachedBatchesByContext.keys)
        for context in contexts {
            guard var batch = cachedBatchesByContext[context],
                  batch.assignments[experimentKey] != nil else {
                continue
            }
            var updated = batch.assignments
            updated.removeValue(forKey: experimentKey)
            batch = CachedBatch(assignments: updated, cachedAt: batch.cachedAt)
            cachedBatchesByContext[context] = batch
            await persistBatchToDisk(batch, context: context, verified: false)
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
        let result = try await client.evaluateExperiments(
            appUserId: context.appUserId,
            appVersion: context.appVersion,
            country: context.country
        )
        try ensureFetchStillCurrent(context: context, generation: generation)

        guard case .success(let dto, let requestId, let signatureVerified) = result else {
            return [:]
        }
        lastRequestId = requestId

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

    private func persistBatchToDisk(_ batch: CachedBatch, context: CacheContext, verified: Bool) async {
        await etagManager.storeFresh(batch, for: resource(for: context), eTag: nil, verified: verified)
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

    private func ensureFetchStillCurrent(context: CacheContext, generation: UInt64) throws {
        try Task.checkCancellation()
        guard inFlightGenerations[context] == generation else {
            throw CancellationError()
        }
    }
}
