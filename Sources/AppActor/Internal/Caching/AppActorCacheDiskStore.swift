import Foundation

/// Actor managing file-based persistence of encrypted cache entries.
///
/// Each resource gets its own AES-GCM encrypted file under `Library/Caches/appactor/http-cache-v2/`.
actor AppActorCacheDiskStore {

    private static let cacheExtension = "cache"
    private let directory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var legacyPurged = false
    private let openCrypto: @Sendable (Data, String) -> AppActorCacheCryptoOpenResult
    private let sealCrypto: @Sendable (Data, String) -> Data?

    init(
        directory: URL? = nil,
        crypto: AppActorCacheCryptoEngine? = nil
    ) {
        let dir = directory ?? Self.defaultDirectory
        self.directory = dir
        self.legacyPurged = (directory != nil)
        if let crypto {
            self.openCrypto = { data, key in crypto.openResult(data, cacheKey: key) }
            self.sealCrypto = { data, key in crypto.seal(data, cacheKey: key) }
        } else {
            self.openCrypto = { data, key in AppActorCacheCrypto.openResult(data, cacheKey: key) }
            self.sealCrypto = { data, key in AppActorCacheCrypto.seal(data, cacheKey: key) }
        }

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        self.decoder = dec
    }

    // MARK: - CRUD

    func load(_ resource: AppActorCacheResource) -> AppActorCacheEntry? {
        let url = fileURL(for: resource)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            Log.cache.debug("Cache read failed for \(resource.cacheKey): \(error.localizedDescription)")
            return nil
        }
        switch openCrypto(rawData, resource.cacheKey) {
        case .opened(let plaintext):
            do {
                return try decoder.decode(AppActorCacheEntry.self, from: plaintext)
            } catch {
                Log.cache.debug("Cache decode failed for \(resource.cacheKey): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        case .corruptedOrTampered:
            Log.cache.warn("Discarding unauthenticated or tampered cache entry for \(resource.cacheKey)")
            try? FileManager.default.removeItem(at: url)
            return nil
        case .keyUnavailable:
            Log.cache.debug("Cache read deferred for \(resource.cacheKey): cache key unavailable")
            return nil
        }
    }

    func save(_ entry: AppActorCacheEntry, for resource: AppActorCacheResource) {
        let plaintext: Data
        do {
            plaintext = try encoder.encode(entry)
        } catch {
            Log.cache.debug("Cache encode failed for \(resource.cacheKey): \(error.localizedDescription)")
            return
        }
        guard let sealed = sealCrypto(plaintext, resource.cacheKey) else {
            Log.cache.debug("Cache seal failed for \(resource.cacheKey)")
            return
        }
        ensureDirectory()
        do {
            try sealed.write(to: fileURL(for: resource), options: .atomic)
        } catch {
            Log.cache.debug("Cache write failed for \(resource.cacheKey): \(error.localizedDescription)")
        }
    }

    func updateTimestamp(for resource: AppActorCacheResource, rotatedETag: String? = nil) {
        guard let entry = load(resource) else { return }
        save(entry.refreshed(eTag: rotatedETag, verifiedAt: AppActorClock.calibratedNow()), for: resource)
    }

    /// Atomically updates timestamp + returns the updated entry in a single actor call.
    func updateTimestampAndLoad(for resource: AppActorCacheResource, rotatedETag: String? = nil) -> AppActorCacheEntry? {
        guard let entry = load(resource) else { return nil }
        let updated = entry.refreshed(eTag: rotatedETag, verifiedAt: AppActorClock.calibratedNow())
        save(updated, for: resource)
        return updated
    }

    /// Sets `cachedAt` to `.distantPast`, preserving data and eTag for conditional requests.
    /// This makes the cache appear stale so the next fetch goes to the server,
    /// but still sends `If-None-Match` for a potential 304 response.
    func resetFreshness(for resource: AppActorCacheResource) {
        guard let entry = load(resource) else { return }
        save(entry.refreshed(cachedAt: .distantPast), for: resource)
    }

    func clear(_ resource: AppActorCacheResource) {
        try? FileManager.default.removeItem(at: fileURL(for: resource))
    }

    func clear(prefix: String) {
        removeEntries(keyPrefixes: [prefix])
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes all cache files whose verification result resolved to `.failed`, and any file
    /// that can't be read or decoded. Keeps `.verified` and `.notRequested` entries intact.
    /// Used for hygiene cleanup at bootstrap when verification mode is enabled.
    func clearAllUnverified() {
        removeEntries { entry in (entry?.resolvedVerification ?? .failed) == .failed }
    }

    /// Removes offerings, remote-config and offline-catalog entries that don't hold a verified
    /// response. Earlier SDK versions accepted unsigned responses on these salt-signed routes,
    /// so such an entry may carry a forged body. Run once per install: this SDK never stores an
    /// unsigned response from those routes, and the catalog it builds from bundled fallback
    /// offerings must survive relaunch.
    func clearUnverifiedSaltRouteEntries() {
        removeEntries(keyPrefixes: [
            AppActorCacheResource.offerings.cacheKey,
            AppActorCacheResource.offlineProductCatalog.cacheKey,
            AppActorCacheResource.remoteConfigsKeyPrefix
        ]) { entry in entry?.resolvedVerification.isVerified != true }
    }

    /// Removes the cache files whose key starts with one of `keyPrefixes` (every file when nil)
    /// and that `shouldRemove` picks. `shouldRemove` gets nil for a file that can't be read or
    /// decoded; without it, every matching file is removed unread.
    private func removeEntries(
        keyPrefixes: [String]? = nil,
        where shouldRemove: ((AppActorCacheEntry?) -> Bool)? = nil
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == Self.cacheExtension || file.pathExtension == "json" {
            let cacheKey = file.deletingPathExtension().lastPathComponent
            if let keyPrefixes, !keyPrefixes.contains(where: { cacheKey.hasPrefix($0) }) {
                continue
            }
            if let shouldRemove {
                let entry: AppActorCacheEntry?
                if file.pathExtension == Self.cacheExtension {
                    guard let raw = try? Data(contentsOf: file) else { continue }
                    switch openCrypto(raw, cacheKey) {
                    case .opened(let plaintext):
                        entry = try? decoder.decode(AppActorCacheEntry.self, from: plaintext)
                    case .corruptedOrTampered:
                        entry = nil
                    case .keyUnavailable:
                        continue
                    }
                } else {
                    entry = nil
                }
                guard shouldRemove(entry) else { continue }
            }
            try? fm.removeItem(at: file)
        }
    }

    // MARK: - Internal

    private func fileURL(for resource: AppActorCacheResource) -> URL {
        directory.appendingPathComponent("\(resource.cacheKey).\(Self.cacheExtension)")
    }

    private func ensureDirectory() {
        let fm = FileManager.default
        if !legacyPurged {
            legacyPurged = true
            let legacyDirectory = directory.deletingLastPathComponent().appendingPathComponent("http-cache", isDirectory: true)
            if fm.fileExists(atPath: legacyDirectory.path) {
                try? fm.removeItem(at: legacyDirectory)
            }
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("appactor/http-cache-v2", isDirectory: true)
    }
}
