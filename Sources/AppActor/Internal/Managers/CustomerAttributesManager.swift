import Foundation

final class AppActorCustomerAttributesManager: @unchecked Sendable {
    fileprivate static let maxQueuedUsers = 10
    fileprivate static let maxQueuedAttributesPerUser = 100
    fileprivate static let maxQueuedIntegrationIdentifiersPerUser = 50
    fileprivate static let maxIntegrationIdentifiersPerRequest = 25

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var flushes: [String: Task<Void, Error>] = [:]
    let trackingStatus: @Sendable () -> String?
    // Writes made before configure belong to this launch only. Never import an
    // ownerless queue from an earlier launch into the first configured project.
    private var staged: PendingState?
    private var storage: any AppActorPaymentStorage
    private var client: (any AppActorPaymentClientProtocol)?

    init(
        storage: (any AppActorPaymentStorage)? = nil,
        client: (any AppActorPaymentClientProtocol)? = nil,
        trackingStatus: @escaping @Sendable () -> String? = { TrackingAuthorization.status }
    ) {
        self.trackingStatus = trackingStatus
        self.storage = storage ?? AppActorUserDefaultsPaymentStorage()
        staged = storage == nil ? PendingState() : nil
        self.client = client
    }

    func updateDependencies(
        storage: any AppActorPaymentStorage,
        client: (any AppActorPaymentClientProtocol)?
    ) {
        let tasks = lock.withLock {
            let tasks = invalidateFlushesLocked()
            self.storage = storage
            self.client = client
            // Configuration has now resolved the current identity. Never send preconfigure
            // writes for a different, previously stored account in this project.
            let pending = staged
            staged = nil
            if let user = storage.currentAppUserId, let writes = pending?.buckets[user] {
                var state = loadState(from: storage)
                var bucket = state.buckets[user] ?? PendingBucket()
                bucket.applyStaged(writes)
                if writes.attribution != nil { state.deliveredAttributionUserIds.remove(user) }
                state.update(bucket, for: user)
                trimQueuedUsers(&state, preserving: user)
                saveState(state, to: storage)
            }
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }

    func cancelInFlight() {
        let tasks = lock.withLock { invalidateFlushesLocked() }
        // Cancellation handlers may call back into the manager.
        tasks.forEach { $0.cancel() }
    }

    private func invalidateFlushesLocked() -> [Task<Void, Error>] {
        generation &+= 1
        let tasks = Array(flushes.values)
        flushes.removeAll()
        return tasks
    }

    func resetToDefaultStorage(clearQueue: Bool) {
        let defaultStorage = AppActorUserDefaultsPaymentStorage()
        let tasks = lock.withLock {
            let tasks = invalidateFlushesLocked()
            if clearQueue {
                storage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
                defaultStorage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
            }
            storage = defaultStorage
            staged = PendingState()
            client = nil
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }

    var currentAppUserId: String? {
        currentStorage().currentAppUserId
    }

    @discardableResult
    func ensureAppUserId() -> String {
        currentStorage().ensureAppUserId()
    }

    func enqueueAttributes(
        appUserId: String,
        attributes: [String: AppActorAttributeValue],
        unsetKeys: [String] = []
    ) throws {
        try mutateState { state in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            bucket.queue(attributes: attributes, unsetKeys: unsetKeys)
            try enforceCaps(bucket)
            bucket.updatedAt = Date()
            state.buckets[appUserId] = bucket
            trimQueuedUsers(&state, preserving: appUserId)
        }
    }

    func enqueueIntegrationIdentifier(
        appUserId: String,
        key: String,
        value: String,
        includeAuthorizedConsent: Bool = false
    ) throws {
        try mutateState { state in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            if includeAuthorizedConsent {
                bucket.queue(attributes: [AppActorAttributeKey.attConsentStatus: .string("authorized")], unsetKeys: [])
            }
            bucket.queue(integrationIdentifiers: [key: value])
            try enforceCaps(bucket)
            bucket.updatedAt = Date()
            state.buckets[appUserId] = bucket
            trimQueuedUsers(&state, preserving: appUserId)
        }
    }

    func unsetIntegrationIdentifier(
        appUserId: String,
        key: String
    ) throws {
        try mutateState { state in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            bucket.queue(integrationIdentifiers: [:], unsetKeys: [key])
            try enforceCaps(bucket)
            bucket.updatedAt = Date()
            state.buckets[appUserId] = bucket
            trimQueuedUsers(&state, preserving: appUserId)
        }
    }

    func enqueueAttribution(
        appUserId: String,
        attribution: AppActorAttribution,
        identifiers: [String: String] = [:]
    ) throws {
        try mutateState { state in
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            bucket.queue(integrationIdentifiers: identifiers)
            try enforceCaps(bucket)
            bucket.attribution = attribution
            bucket.updatedAt = Date()
            state.buckets[appUserId] = bucket
            trimQueuedUsers(&state, preserving: appUserId)
        }
    }

    /// Moves `appUserId`'s queue state to `newAppUserId`, which the server has folded it into:
    /// its queued writes go under what that user has queued (they are newer) and before any made
    /// from now on. Its attribution, queued or already delivered, replaces `newAppUserId`'s
    /// older queued attribution: on the server the newer attribution wins.
    func moveQueuedMutations(from appUserId: String, to newAppUserId: String) {
        lock.withLock {
            guard appUserId != newAppUserId else { return }
            var state = loadState(from: storage)
            let moved = state.buckets[appUserId]
            let wasDelivered = state.deliveredAttributionUserIds.contains(appUserId)
            if let keys = state.idfaKeys.removeValue(forKey: appUserId) {
                state.idfaKeys[newAppUserId, default: []].formUnion(keys)
                saveState(state, to: storage)
            }
            guard moved != nil || wasDelivered else { return }

            var bucket = state.buckets[newAppUserId] ?? PendingBucket()
            if let moved {
                bucket.queue(attributes: moved.attributes, unsetKeys: moved.unsetAttributeKeys)
                bucket.queue(integrationIdentifiers: moved.integrationIdentifiers, unsetKeys: moved.unsetIntegrationIdentifierKeys)
            }
            if let attribution = moved?.attribution {
                bucket.attribution = attribution
            } else if wasDelivered {
                bucket.attribution = nil
            }
            // Too many to queue for one user: left under the old ID, which the server resolves to
            // the same user.
            guard (try? enforceCaps(bucket)) != nil else { return }
            bucket.updatedAt = Date()
            state.update(bucket, for: newAppUserId)
            state.buckets.removeValue(forKey: appUserId)
            state.deliveredAttributionUserIds.remove(appUserId)
            if wasDelivered,
               state.buckets.contains(where: { $0.key != newAppUserId && $0.value.attribution != nil }) {
                state.deliveredAttributionUserIds.insert(newAppUserId)
            }
            state.pruneDeliveredAttributionUserIdsIfNeeded()
            trimQueuedUsers(&state, preserving: newAppUserId)
            saveState(state, to: storage)
        }
    }

    /// Remember which destinations may need a delete, never a second copy of the ID.
    private func rememberIDFA(_ keys: [String], appUserId: String, generation: UInt64) throws {
        guard !keys.isEmpty else { return }
        try mutateState(generation: generation) { $0.idfaKeys[appUserId, default: []].formUnion(keys) }
    }

    // Purge before any network call. An unrelated offline write must not keep a
    // revoked ID in storage until connectivity returns.
    private func reconcileIDFA(appUserId: String, generation: UInt64) {
        lock.withLock {
            guard generation == self.generation else { return }
            var state = loadState(from: storage)
            var bucket = state.buckets[appUserId] ?? PendingBucket()
            let pendingIDs = bucket.integrationIdentifiers.keys.filter(TrackingAuthorization.isIDFA)
            let idfa = AppActorAttributeKey.idfa
            let consent = AppActorAttributeKey.attConsentStatus
            guard state.idfaKeys[appUserId] != nil || bucket.attributes[idfa] != nil ||
                  bucket.attributes[consent] == .string("authorized") || !pendingIDs.isEmpty else { return }
            let status = trackingStatus()
            guard status != "authorized" else { return }

            bucket.attributes.removeValue(forKey: idfa)
            if bucket.attributes[consent] == .string("authorized") {
                bucket.attributes.removeValue(forKey: consent)
            }
            for key in pendingIDs { bucket.integrationIdentifiers.removeValue(forKey: key) }
            if let status, status == "denied" || status == "restricted" {
                bucket.queue(attributes: [consent: .string(status)], unsetKeys: [])
                let sent = state.idfaKeys.removeValue(forKey: appUserId) ?? []
                storage.setAutomaticProfileContextFingerprint(nil, appUserId: appUserId)
                if sent.contains(idfa) {
                    bucket.queue(attributes: [:], unsetKeys: [idfa])
                }
                bucket.queue(integrationIdentifiers: [:], unsetKeys: sent.filter { $0 != idfa }.sorted())
            }
            state.update(bucket, for: appUserId)
            saveState(state, to: storage)
        }
    }

    /// Delivers the user's queued mutations.
    ///
    /// A transient failure (network, 429, 5xx) stops the flush and keeps everything queued.
    /// A payload the server rejects for good (400, 409, 413, 422) is logged and dropped, so one
    /// bad value can't hold back everything queued behind it, and it isn't thrown to whichever
    /// later call happens to flush. The server rejects a whole PATCH for one bad key, so a
    /// rejected batch is split in halves until the bad keys are isolated.
    func flush(appUserId: String) async throws {
        let task = try lock.withLock {
            try Task.checkCancellation()
            if let existing = flushes[appUserId] { return existing }
            let task = Task { [generation] in try await drain(appUserId: appUserId, generation: generation) }
            flushes[appUserId] = task
            return task
        }
        try await task.value
    }

    private func drain(appUserId: String, generation: UInt64) async throws {
        while true {
            reconcileIDFA(appUserId: appUserId, generation: generation)
            // Retire under the queue lock so a racing enqueue never joins an empty drain.
            let next = try lock.withLock { () throws -> (any AppActorPaymentClientProtocol, PendingBucket)? in
                guard generation == self.generation else { throw CancellationError() }
                guard let client, let bucket = loadState(from: storage).buckets[appUserId], !bucket.isEmpty else {
                    flushes[appUserId] = nil
                    return nil
                }
                return (client, bucket)
            }
            guard let (client, bucket) = next else { return }
            do {
                // Recheck at each send, including retries and split batches.
                if !bucket.attributes.isEmpty {
                    try await deliverIsolatingRejections(bucket.attributes) { attributes in
                        var attributes = attributes
                        if let id = attributes[AppActorAttributeKey.idfa] {
                            if case .string(let value) = id, TrackingAuthorization.validIDFA(value), self.trackingStatus() == "authorized" {
                                try self.rememberIDFA([AppActorAttributeKey.idfa], appUserId: appUserId, generation: generation)
                            } else {
                                attributes.removeValue(forKey: AppActorAttributeKey.idfa)
                            }
                        }
                        guard !attributes.isEmpty else { return }
                        _ = try await client.patchAttributes(
                            appUserId: appUserId,
                            request: AppActorSetAttributesRequest(attributes: attributes)
                        )
                    } remove: { attributes in
                        self.removeFlushedAttributes(appUserId: appUserId, attributes: attributes, generation: generation)
                    }
                }

                for key in bucket.unsetAttributeKeys {
                    try await deliver {
                        do {
                            _ = try await client.deleteAttribute(appUserId: appUserId, key: key)
                        } catch let error as AppActorError where error.httpStatus == 404 {
                            // The server has no such user yet, so there is nothing to unset.
                        }
                    }
                    removeFlushedUnset(appUserId: appUserId, key: key, generation: generation)
                }

                for identifiers in integrationIdentifierBatches(bucket.integrationIdentifiers) {
                    try await deliverIsolatingRejections(identifiers) { identifiers in
                        let identifiers = identifiers.filter { key, value in
                            !TrackingAuthorization.isIDFA(key) ||
                                (TrackingAuthorization.validIDFA(value) && self.trackingStatus() == "authorized")
                        }
                        guard !identifiers.isEmpty else { return }
                        try self.rememberIDFA(identifiers.keys.filter(TrackingAuthorization.isIDFA), appUserId: appUserId, generation: generation)
                        _ = try await client.patchIntegrationIdentifiers(
                            appUserId: appUserId,
                            request: AppActorSetIntegrationIdentifiersRequest(integrationIdentifiers: identifiers)
                        )
                    } remove: { identifiers in
                        self.removeFlushedIntegrationIdentifiers(appUserId: appUserId, identifiers: identifiers, generation: generation)
                    }
                }

                for key in bucket.unsetIntegrationIdentifierKeys {
                    try await deliver {
                        do {
                            _ = try await client.deleteIntegrationIdentifier(appUserId: appUserId, key: key)
                        } catch let error as AppActorError where error.httpStatus == 404 {
                            // Already absent.
                        }
                    }
                    removeFlushedUnsetIntegrationIdentifier(appUserId: appUserId, key: key, generation: generation)
                }

                if let attribution = bucket.attribution {
                    let delivered = try await deliver {
                        _ = try await client.patchAttribution(
                            appUserId: appUserId,
                            request: AppActorUpdateAttributionRequest(attribution: attribution)
                        )
                    }
                    removeFlushedAttribution(appUserId: appUserId, attribution: attribution, delivered: delivered, generation: generation)
                }
            } catch {
                lock.withLock {
                    if generation == self.generation { flushes[appUserId] = nil }
                }
                guard (error as? AppActorError)?.isTransient == true else { throw error }
                Log.customer.debug("Customer attribute flush deferred: \(error.localizedDescription)")
                return
            }
        }
    }

    /// Runs one request. Returns `true` when it was delivered and `false` when the server
    /// rejected its payload for good; anything else is rethrown.
    @discardableResult
    private func deliver(_ send: () async throws -> Void) async throws -> Bool {
        try Task.checkCancellation()
        do {
            try await send()
            return true
        } catch let error as AppActorError where error.isPermanentClientError {
            Log.customer.warn("Customer attribute mutation rejected by the server; dropping it: \(error.localizedDescription)")
            return false
        }
    }

    /// Sends `values` in one request. If the server rejects it, the keys are split in halves and
    /// each half is sent again, so a single bad key among n costs about 2·log2(n) requests and
    /// only the keys the server rejects on their own are dropped.
    private func deliverIsolatingRejections<Value>(
        _ values: [String: Value],
        send: ([String: Value]) async throws -> Void,
        remove: ([String: Value]) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard values.count > 1 else {
            try await deliver { try await send(values) }
            remove(values)
            return
        }
        do {
            try await send(values)
            remove(values)
        } catch let error as AppActorError where error.isPermanentClientError {
            let keys = values.keys.sorted()
            for half in [keys[..<(keys.count / 2)], keys[(keys.count / 2)...]] {
                let subset = Dictionary(uniqueKeysWithValues: half.map { ($0, values[$0]!) })
                try await deliverIsolatingRejections(subset, send: send, remove: remove)
            }
        }
    }

    func pendingBucket(appUserId: String) -> PendingBucket? {
        lock.withLock {
            loadState(from: storage).buckets[appUserId]
        }
    }

    func pendingUserIds() -> [String] {
        lock.withLock {
            let state = loadState(from: storage)
            return Set(state.buckets.keys).union(state.idfaKeys.keys).sorted()
        }
    }

    private func removeFlushedAttributes(
        appUserId: String,
        attributes: [String: AppActorAttributeValue],
        generation: UInt64
    ) {
        try? mutateState(generation: generation) { state in
            guard var bucket = state.buckets[appUserId] else { return }
            for (key, value) in attributes where bucket.attributes[key] == value {
                bucket.attributes.removeValue(forKey: key)
            }
            state.update(bucket, for: appUserId)
        }
    }

    private func removeFlushedUnset(appUserId: String, key: String, generation: UInt64) {
        try? mutateState(generation: generation) { state in
            guard var bucket = state.buckets[appUserId] else { return }
            bucket.unsetAttributeKeys.removeAll { $0 == key }
            state.update(bucket, for: appUserId)
        }
    }

    private func removeFlushedIntegrationIdentifiers(
        appUserId: String,
        identifiers: [String: String],
        generation: UInt64
    ) {
        try? mutateState(generation: generation) { state in
            guard var bucket = state.buckets[appUserId] else { return }
            for (key, value) in identifiers where bucket.integrationIdentifiers[key] == value {
                bucket.integrationIdentifiers.removeValue(forKey: key)
            }
            state.update(bucket, for: appUserId)
        }
    }

    private func removeFlushedUnsetIntegrationIdentifier(appUserId: String, key: String, generation: UInt64) {
        try? mutateState(generation: generation) { state in
            guard var bucket = state.buckets[appUserId] else { return }
            bucket.unsetIntegrationIdentifierKeys.removeAll { $0 == key }
            state.update(bucket, for: appUserId)
        }
    }

    private func integrationIdentifierBatches(_ identifiers: [String: String]) -> [[String: String]] {
        var batches: [[String: String]] = []
        var current: [String: String] = [:]

        for key in identifiers.keys.sorted() {
            current[key] = identifiers[key]
            if current.count == Self.maxIntegrationIdentifiersPerRequest {
                batches.append(current)
                current = [:]
            }
        }

        if !current.isEmpty {
            batches.append(current)
        }

        return batches
    }

    /// Removes a delivered or permanently rejected attribution from the queue.
    ///
    /// When delivered while another user still holds a queued attribution, remembers `appUserId`
    /// so a subsequent `logIn` fold clears the older user's stale queued attribution.
    private func removeFlushedAttribution(
        appUserId: String,
        attribution: AppActorAttribution,
        delivered: Bool,
        generation: UInt64
    ) {
        try? mutateState(generation: generation) { state in
            if var bucket = state.buckets[appUserId] {
                if bucket.attribution == attribution {
                    bucket.attribution = nil
                }
                state.update(bucket, for: appUserId)
            }
            if delivered,
               state.buckets.contains(where: { $0.key != appUserId && $0.value.attribution != nil }) {
                state.deliveredAttributionUserIds.insert(appUserId)
            }
            state.pruneDeliveredAttributionUserIdsIfNeeded()
        }
    }

    private func mutateState(generation: UInt64? = nil, _ mutate: (inout PendingState) throws -> Void) throws {
        try lock.withLock {
            if let generation, generation != self.generation { throw CancellationError() }
            var state = loadState(from: storage)
            try mutate(&state)
            saveState(state, to: storage)
        }
    }

    private func currentStorage() -> any AppActorPaymentStorage {
        lock.withLock { storage }
    }

    private func loadState(from storage: any AppActorPaymentStorage) -> PendingState {
        if let staged { return staged }
        guard let raw = storage.string(forKey: AppActorPaymentStorageKey.customerAttributesQueue),
              let data = raw.data(using: .utf8),
              let state = try? Self.makeDecoder().decode(PendingState.self, from: data) else {
            return PendingState()
        }
        return state
    }

    private func saveState(_ state: PendingState, to storage: any AppActorPaymentStorage) {
        var state = state
        state.pruneDeliveredAttributionUserIdsIfNeeded()
        if staged != nil {
            staged = state
            return
        }
        guard !state.isEmpty else {
            storage.remove(forKey: AppActorPaymentStorageKey.customerAttributesQueue)
            return
        }
        if let data = try? Self.makeEncoder().encode(state),
           let raw = String(data: data, encoding: .utf8) {
            storage.set(raw, forKey: AppActorPaymentStorageKey.customerAttributesQueue)
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

private func enforceCaps(_ bucket: AppActorCustomerAttributesManager.PendingBucket) throws {
    guard bucket.attributes.count + bucket.unsetAttributeKeys.count <= AppActorCustomerAttributesManager.maxQueuedAttributesPerUser else {
        throw AppActorError.validationError("Too many queued customer attribute mutations")
    }
    guard bucket.integrationIdentifiers.count + bucket.unsetIntegrationIdentifierKeys.count <= AppActorCustomerAttributesManager.maxQueuedIntegrationIdentifiersPerUser else {
        throw AppActorError.validationError("Too many queued integration identifiers")
    }
}

private func trimQueuedUsers(
    _ state: inout AppActorCustomerAttributesManager.PendingState,
    preserving appUserId: String
) {
    if state.buckets.count > AppActorCustomerAttributesManager.maxQueuedUsers {
        let removable = state.buckets
            .filter { key, _ in key != appUserId }
            .sorted { $0.value.updatedAt < $1.value.updatedAt }
        for (key, _) in removable.prefix(state.buckets.count - AppActorCustomerAttributesManager.maxQueuedUsers) {
            state.buckets.removeValue(forKey: key)
        }
    }
    state.pruneDeliveredAttributionUserIdsIfNeeded()
}

extension AppActorCustomerAttributesManager {
    struct PendingState: Codable, Sendable, Equatable {
        var buckets: [String: PendingBucket] = [:]
        var deliveredAttributionUserIds: Set<String> = []
        var idfaKeys: [String: Set<String>] = [:]

        init() {}

        private enum CodingKeys: String, CodingKey {
            case buckets
            case deliveredAttributionUserIds
            case idfaKeys
        }

        private enum LegacyCodingKeys: String, CodingKey {
            case customAttributionSnapshots
            case deliveredAttributions
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            buckets = try container.decodeIfPresent([String: PendingBucket].self, forKey: .buckets) ?? [:]
            idfaKeys = try container.decodeIfPresent([String: Set<String>].self, forKey: .idfaKeys) ?? [:]
            var deliveredUserIds = try container.decodeIfPresent(Set<String>.self, forKey: .deliveredAttributionUserIds) ?? []

            let hasQueuedAttribution = buckets.values.contains { $0.attribution != nil }
            if hasQueuedAttribution {
                let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
                if let legacyDelivered = try legacyContainer.decodeIfPresent([String: AppActorAttribution].self, forKey: .deliveredAttributions) {
                    for (userId, legacyAttribution) in legacyDelivered where buckets[userId]?.attribution != legacyAttribution {
                        deliveredUserIds.insert(userId)
                    }
                }
                if let legacySnapshots = try legacyContainer.decodeIfPresent([String: AppActorAttribution].self, forKey: .customAttributionSnapshots) {
                    for userId in legacySnapshots.keys where buckets[userId]?.attribution == nil {
                        deliveredUserIds.insert(userId)
                    }
                }
            } else {
                deliveredUserIds.removeAll()
            }

            deliveredAttributionUserIds = deliveredUserIds
        }

        var isEmpty: Bool {
            buckets.isEmpty && deliveredAttributionUserIds.isEmpty && idfaKeys.isEmpty
        }

        mutating func pruneDeliveredAttributionUserIdsIfNeeded() {
            if !buckets.values.contains(where: { $0.attribution != nil }) {
                deliveredAttributionUserIds.removeAll()
            }
        }

        mutating func update(_ bucket: PendingBucket, for appUserId: String) {
            if bucket.isEmpty {
                buckets.removeValue(forKey: appUserId)
            } else {
                buckets[appUserId] = bucket
            }
            pruneDeliveredAttributionUserIdsIfNeeded()
        }
    }

    struct PendingBucket: Codable, Sendable, Equatable {
        var attributes: [String: AppActorAttributeValue] = [:]
        var unsetAttributeKeys: [String] = []
        var integrationIdentifiers: [String: String] = [:]
        var unsetIntegrationIdentifierKeys: [String] = []
        var attribution: AppActorAttribution?
        var updatedAt: Date = Date()

        init(
            attributes: [String: AppActorAttributeValue] = [:],
            unsetAttributeKeys: [String] = [],
            integrationIdentifiers: [String: String] = [:],
            unsetIntegrationIdentifierKeys: [String] = [],
            attribution: AppActorAttribution? = nil,
            updatedAt: Date = Date()
        ) {
            self.attributes = attributes
            self.unsetAttributeKeys = unsetAttributeKeys
            self.integrationIdentifiers = integrationIdentifiers
            self.unsetIntegrationIdentifierKeys = unsetIntegrationIdentifierKeys
            self.attribution = attribution
            self.updatedAt = updatedAt
        }

        private enum CodingKeys: String, CodingKey {
            case attributes
            case unsetAttributeKeys
            case integrationIdentifiers
            case unsetIntegrationIdentifierKeys
            case attribution
            case updatedAt
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            attributes = try container.decodeIfPresent([String: AppActorAttributeValue].self, forKey: .attributes) ?? [:]
            unsetAttributeKeys = try container.decodeIfPresent([String].self, forKey: .unsetAttributeKeys) ?? []
            integrationIdentifiers = try container.decodeIfPresent([String: String].self, forKey: .integrationIdentifiers) ?? [:]
            unsetIntegrationIdentifierKeys = try container.decodeIfPresent([String].self, forKey: .unsetIntegrationIdentifierKeys) ?? []
            attribution = try container.decodeIfPresent(AppActorAttribution.self, forKey: .attribution)
            updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        }

        // Both queues are independently bounded. When merging, reserve space for
        // consent and IDFA deletions before ordinary deletes and new values.
        mutating func applyStaged(_ newer: PendingBucket) {
            queue(attributes: newer.attributes, unsetKeys: newer.unsetAttributeKeys)
            queue(integrationIdentifiers: newer.integrationIdentifiers, unsetKeys: newer.unsetIntegrationIdentifierKeys)
            if let attribution = newer.attribution { self.attribution = attribution }
            updatedAt = newer.updatedAt
            Self.limit(&attributes, unsets: &unsetAttributeKeys, newer: newer.attributes,
                       max: AppActorCustomerAttributesManager.maxQueuedAttributesPerUser)
            Self.limit(&integrationIdentifiers, unsets: &unsetIntegrationIdentifierKeys, newer: newer.integrationIdentifiers,
                       max: AppActorCustomerAttributesManager.maxQueuedIntegrationIdentifiersPerUser)
        }

        private static func limit<Value>(
            _ values: inout [String: Value], unsets: inout [String], newer: [String: Value], max: Int
        ) {
            guard values.count + unsets.count > max else { return }
            let consent: Set<String> = [
                AppActorAttributeKey.attConsentStatus, AppActorAttributeKey.tcString,
                AppActorAttributeKey.adUserData, AppActorAttributeKey.adPersonalization
            ]
            let protectedDeletes = unsets.reversed().filter {
                consent.contains($0) || $0 == AppActorAttributeKey.idfa || TrackingAuthorization.isIDFA($0)
            }
            var keep = Set(protectedDeletes.prefix(max))
            for key in values.keys.sorted() where keep.count < max && consent.contains(key) { keep.insert(key) }
            for key in unsets.reversed() where keep.count < max { keep.insert(key) }
            for key in newer.keys.sorted() where keep.count < max { keep.insert(key) }
            for key in values.keys.sorted() where keep.count < max { keep.insert(key) }
            unsets.removeAll { !keep.contains($0) }
            values = values.filter { keep.contains($0.key) }
        }

        mutating func queue(attributes: [String: AppActorAttributeValue], unsetKeys: [String]) {
            Self.queue(attributes, unsets: unsetKeys, into: &self.attributes, unsetKeys: &unsetAttributeKeys)
        }

        mutating func queue(integrationIdentifiers: [String: String], unsetKeys: [String] = []) {
            Self.queue(
                integrationIdentifiers, unsets: unsetKeys,
                into: &self.integrationIdentifiers, unsetKeys: &unsetIntegrationIdentifierKeys
            )
        }

        /// Queues sets and unsets over what is queued; the later one for a key wins.
        private static func queue<Value>(
            _ sets: [String: Value],
            unsets: [String],
            into values: inout [String: Value],
            unsetKeys: inout [String]
        ) {
            for (key, value) in sets {
                values[key] = value
                unsetKeys.removeAll { $0 == key }
            }
            for key in unsets {
                values.removeValue(forKey: key)
                if !unsetKeys.contains(key) {
                    unsetKeys.append(key)
                }
            }
        }

        var isEmpty: Bool {
            attributes.isEmpty
                && unsetAttributeKeys.isEmpty
                && integrationIdentifiers.isEmpty
                && unsetIntegrationIdentifierKeys.isEmpty
                && attribution == nil
        }
    }
}
