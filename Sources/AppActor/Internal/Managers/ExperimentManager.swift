import Foundation

/// Manages the batch experiment pipeline:
/// `POST /v1/experiments/evaluate` → context-scoped memory & disk cache →
/// deduped `POST /v1/experiments/exposures` + offering override resolution.
///
/// Features:
/// - **Batch evaluation**: one `POST /v1/experiments/evaluate` resolves every experiment key for the current context.
/// - **Single-flight per context**: concurrent evaluations for the same targeting context coalesce into one request.
/// - **Revision-aware TTL + encrypted disk fallback**: serves offline assignments safely on network/5xx errors.
/// - **Deduped explicit exposures**: reports each non-holdout explicit assignment at most once per enrollment.
actor AppActorExperimentManager {

    // MARK: - Dependencies

    private let client: AppActorPaymentClientProtocol
    private let etagManager: AppActorETagManager
    private let storage: (any AppActorPaymentStorage)?
    private let apiKeyHash: String
    private let onInvalidation: (@MainActor @Sendable (AppActorExperimentManager) -> Void)?
    private let dateProvider: @Sendable () -> Date

    // MARK: - In-Memory State

    struct CacheContext: Hashable, Codable, Sendable {
        let appUserId: String
        let appVersion: String?
        let country: String?
        let entitlements: [String]

        // Prevent an old lock from becoming valid again after A → B → relaunch as A.
        var fingerprint: String {
            let fields = [appUserId, appVersion ?? "", country ?? ""] + entitlements
            return PublicCatalog.hash((try? JSONEncoder().encode(fields)) ?? Data())
        }
    }

    struct CachedBatch: Codable, Sendable {
        let assignments: [String: AppActorExperimentAssignment]
        let cachedAt: Date
        var context: CacheContext?
        var revision: String?
        var negativeTTL: TimeInterval?
        var hasActiveExperiments: Bool?
        var catalogGeneration: UUID?
    }

    private struct CatalogState: Codable, Sendable {
        var hints: ExperimentHints
        var receivedAt: Date
        var generation: UUID
    }

    private var catalog: CatalogState?
    private var catalogLoaded = false
    // A persisted negative is reusable only via the batch for its original context.
    private var canUseCatalogNegative = false
    private var invalidationGeneration: UInt64 = 0

    private func loadCatalog() async {
        guard !catalogLoaded else { return }
        let entry = await etagManager.cached(CatalogState.self, for: .experimentCatalog)
        guard !catalogLoaded else { return }
        catalog = entry?.value
        catalogLoaded = true
    }

    func observeCatalog(_ hints: ExperimentHints?) async {
        guard let hints else { return }
        await loadCatalog()
        let previous = catalog?.hints
        let changed = hints.revision != nil && hints.revision != previous?.revision
        let activated = hints.hasActive == true && (previous?.hasActive == false ||
            cachedBatchesByContext.values.contains { $0.hasActiveExperiments == false })
        var merged = hints
        merged.revision = hints.revision ?? previous?.revision
        if !changed {
            merged.hasActive = hints.hasActive ?? previous?.hasActive
            merged.negativeTtlSeconds = hints.negativeTtlSeconds ?? previous?.negativeTtlSeconds
        }
        let generation = changed || activated ? UUID() : catalog?.generation ?? UUID()
        let state = CatalogState(hints: merged, receivedAt: dateProvider(), generation: generation)
        catalog = state
        canUseCatalogNegative = hints.hasActive == false
        if changed || activated {
            for task in inFlightTasks.values { task.cancel() }
            inFlightGenerations.removeAll()
            inFlightTasks.removeAll()
            cachedBatchesByContext.removeAll()
        }
        await etagManager.storeFresh(state, for: .experimentCatalog, eTag: nil, verified: true)
        if changed || activated { await onInvalidation?(self) }
    }

    private func compatible(_ batch: CachedBatch, with context: CacheContext) -> Bool {
        guard batch.context == nil || batch.context == context else { return false }
        if let last = storage?.string(forKey: AppActorPaymentStorageKey.lastExperimentContext),
           last != context.fingerprint { return false }
        if let revision = catalog?.hints.revision, batch.revision != revision { return false }
        if batch.hasActiveExperiments == false, catalog?.hints.hasActive == true,
           let received = catalog?.receivedAt, received > batch.cachedAt { return false }
        if let epoch = batch.catalogGeneration, let catalog, epoch != catalog.generation { return false }
        return true
    }

    private func fresh(_ batch: CachedBatch) -> Bool {
        let age = dateProvider().timeIntervalSince(batch.cachedAt)
        let locked = !batch.assignments.isEmpty && batch.revision != nil && batch.revision == catalog?.hints.revision
        let ttl = batch.negativeTTL ?? (locked ? 86400 : Self.cacheTTL)
        return age >= -AppActorETagManager.maxClockBackwardDrift && age < ttl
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
        onInvalidation: (@MainActor @Sendable (AppActorExperimentManager) -> Void)? = nil,
        dateProvider: @escaping @Sendable () -> Date = { AppActorClock.calibratedNow() }
    ) {
        self.client = client
        self.etagManager = etagManager
        self.storage = storage
        self.onInvalidation = onInvalidation
        self.apiKeyHash = AppActorCacheResource.apiKeyHash(apiKey)
        self.dateProvider = dateProvider
    }

    // MARK: - Batch Evaluation & Assignment Access

    /// Evaluates all assignable experiments for the given user & targeting context.
    ///
    /// Returns the context-matched batch immediately if fresh unless `forceRefresh` is `true`.
    /// Falls back to encrypted disk cache on network/5xx errors.
    @discardableResult
    func evaluateAll(
        appUserId: String,
        appVersion: String?,
        country: String?,
        activeEntitlementKeys: Set<String> = [],
        forceRefresh: Bool = false
    ) async throws -> [String: AppActorExperimentAssignment] {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country,
                                        activeEntitlementKeys: activeEntitlementKeys)
        let generation = invalidationGeneration
        let previous = lastCacheContext
        lastCacheContext = context
        await loadCatalog()
        if !forceRefresh {
            if cachedBatchesByContext[context] == nil, let batch = await loadBatchFromDisk(context: context),
               cachedBatchesByContext[context] == nil {
                cachedBatchesByContext[context] = batch
            }
            guard generation == invalidationGeneration else { throw CancellationError() }
            let cached = cachedBatchesByContext[context]
            let changedContext = previous != nil && previous != context
            if changedContext { canUseCatalogNegative = false }
            if !changedContext, let cached, compatible(cached, with: context), fresh(cached) {
                return cached.assignments
            }
            if !changedContext, canUseCatalogNegative, let catalog, catalog.hints.hasActive == false,
               cached?.assignments.isEmpty != false {
                let ttl = catalog.hints.negativeTtlSeconds ?? 900
                let negative = CachedBatch(assignments: [:], cachedAt: catalog.receivedAt, context: context,
                                           revision: catalog.hints.revision, negativeTTL: ttl,
                                           hasActiveExperiments: false, catalogGeneration: catalog.generation)
                if fresh(negative) {
                    storage?.set(context.fingerprint, forKey: AppActorPaymentStorageKey.lastExperimentContext)
                    cachedBatchesByContext[context] = negative
                    await etagManager.storeFresh(negative, for: resource(for: context), eTag: nil, verified: true)
                    return [:]
                }
            }
        }
        guard generation == invalidationGeneration else { throw CancellationError() }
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
        country: String?,
        activeEntitlementKeys: Set<String> = []
    ) async -> [String: AppActorExperimentAssignment]? {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country, activeEntitlementKeys: activeEntitlementKeys)
        if let memory = cachedBatchesByContext[context], compatible(memory, with: context) {
            lastCacheContext = context
            return memory.assignments
        }
        return await seedFromDiskCache(appUserId: appUserId, appVersion: appVersion, country: country, activeEntitlementKeys: activeEntitlementKeys)
    }

    /// Synchronously warms memory cache from disk (zero network calls) for `configure()` startup.
    @discardableResult
    func seedFromDiskCache(
        appUserId: String,
        appVersion: String?,
        country: String?,
        activeEntitlementKeys: Set<String> = []
    ) async -> [String: AppActorExperimentAssignment]? {
        let context = normalizedContext(appUserId: appUserId, appVersion: appVersion, country: country, activeEntitlementKeys: activeEntitlementKeys)
        let generation = invalidationGeneration
        await loadCatalog()
        guard let batch = await loadBatchFromDisk(context: context), generation == invalidationGeneration else {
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
        let item = PendingExposure(
            appUserId: appUserId,
            key: Self.exposureDedupKey(appUserId: appUserId, assignment: assignment),
            request: .init(experimentId: assignment.experimentId, variantId: assignment.variantId),
            createdAt: dateProvider()
        )
        return try await sendExposure(item)
    }

    private struct PendingExposure: Codable, Sendable {
        let appUserId: String
        let key: String
        let request: AppActorExperimentExposureRequestDTO
        let createdAt: Date

        var suppressionKey: String {
            "appactor_exposure_404_" + PublicCatalog.hash(Data(key.utf8))
        }
    }

    private var draining: Set<String> = []
    private var scheduledDrain: Task<Void, Never>?
    private var exposureGeneration: UInt64 = 0

    private func pendingExposures() -> [PendingExposure] {
        guard let raw = storage?.string(forKey: AppActorPaymentStorageKey.pendingExperimentExposures),
              let items = try? JSONDecoder().decode([PendingExposure].self, from: Data(raw.utf8)) else { return [] }
        let now = dateProvider()
        return items.filter { now.timeIntervalSince($0.createdAt) < 7 * 86400 }
    }

    private func saveExposures(_ items: [PendingExposure]) {
        guard !items.isEmpty else {
            storage?.remove(forKey: AppActorPaymentStorageKey.pendingExperimentExposures)
            return
        }
        if let data = try? JSONEncoder().encode(items.suffix(50)) {
            storage?.set(String(decoding: data, as: UTF8.self), forKey: AppActorPaymentStorageKey.pendingExperimentExposures)
        }
    }

    private func updateQueue(_ item: PendingExposure, retry: Bool) {
        var pending = pendingExposures()
        if retry {
            if !pending.contains(where: { $0.key == item.key }) { pending.append(item) }
        } else {
            pending.removeAll { $0.key == item.key }
        }
        saveExposures(pending)
    }

    func clearPendingExposures() {
        scheduledDrain?.cancel()
        scheduledDrain = nil
        exposureGeneration &+= 1
        saveExposures([])
    }

    func scheduleExposureDrain(appUserId: String) {
        guard storage?.string(forKey: AppActorPaymentStorageKey.pendingExperimentExposures) != nil else { return }
        scheduledDrain = Task { await drainExposures(appUserId: appUserId) }
    }

    func drainExposures(appUserId: String) async {
        guard draining.insert(appUserId).inserted else { return }
        defer { draining.remove(appUserId) }
        let generation = exposureGeneration
        let items = pendingExposures()
        saveExposures(items)
        for item in items where item.appUserId == appUserId {
            guard !Task.isCancelled, generation == exposureGeneration else { return }
            _ = try? await sendExposure(item)
        }
    }

    private func sendExposure(_ item: PendingExposure) async throws -> Bool {
        hydrateReportedExposuresIfNeeded()
        let key = item.key
        guard !reportedExposureKeys.contains(key), storage?.string(forKey: item.suppressionKey) == nil else {
            updateQueue(item, retry: false)
            return false
        }
        guard inFlightExposureKeys.insert(key).inserted else { return false }
        defer { inFlightExposureKeys.remove(key) }

        let generation = exposureGeneration
        let snapshot = captureStickyGeneration(for: item.appUserId)
        let token = await loadStickyToken(for: item.appUserId)
        guard generation == exposureGeneration else { return false }
        do {
            let result = try await client.postExperimentExposure(
                appUserId: item.appUserId, request: item.request, stickyToken: token
            )
            guard generation == exposureGeneration else { return false }
            if result.accepted { markExposureReported(key) }
            updateQueue(item, retry: !result.accepted)
            if let updated = result.stickyToken {
                await persistStickyTokenIfCurrent(updated, for: item.appUserId, expectedSnapshot: snapshot,
                                                  verified: result.signatureVerified)
            }
            return result.accepted
        } catch {
            guard generation == exposureGeneration else { throw error }
            let failure = error as? AppActorError
            if failure?.httpStatus == 404 && failure?.isSignatureVerified == true {
                storage?.set("1", forKey: item.suppressionKey)
                updateQueue(item, retry: false)
            } else if failure?.isNetworkOrServerError == true || failure?.httpStatus == 429 || error is URLError {
                updateQueue(item, retry: true)
            }
            throw error
        }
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
        invalidationGeneration &+= 1
        canUseCatalogNegative = false
        lastRequestId = nil
        guard let appUserId = AppActorPaymentValidation.nonBlankAppUserId(appUserId) else {
            for (_, task) in inFlightTasks {
                task.cancel()
            }
            inFlightTasks.removeAll()
            inFlightGenerations.removeAll()
            cachedBatchesByContext.removeAll()
            lastCacheContext = nil
            storage?.remove(forKey: AppActorPaymentStorageKey.lastExperimentContext)
            reportedExposureKeys.removeAll()
            inFlightExposureKeys.removeAll()
            didHydrateReportedExposures = false
            if clearStickyToken {
                clearPendingExposures()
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

        canUseCatalogNegative = false
        if dto.hasActiveExperiments == false { mapped.removeAll() }
        let negativeTTL = mapped.isEmpty ? (dto.negativeTtlSeconds ?? catalog?.hints.negativeTtlSeconds ?? 900) : nil
        let batch = CachedBatch(assignments: mapped, cachedAt: dateProvider(), context: context,
                                revision: dto.revision ?? catalog?.hints.revision,
                                negativeTTL: negativeTTL, hasActiveExperiments: dto.hasActiveExperiments,
                                catalogGeneration: catalog?.generation)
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
        storage?.set(context.fingerprint, forKey: AppActorPaymentStorageKey.lastExperimentContext)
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
        return compatible(entry.value, with: context) ? entry.value : nil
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

    private func normalizedContext(appUserId: String, appVersion: String?, country: String?, activeEntitlementKeys: Set<String>) -> CacheContext {
        CacheContext(
            appUserId: appUserId,
            appVersion: normalizedOptional(appVersion),
            country: normalizedOptional(country)?.uppercased(),
            entitlements: activeEntitlementKeys.sorted()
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
