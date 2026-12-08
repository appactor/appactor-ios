import XCTest
import StoreKit
@testable import AppActor

// MARK: - Helpers

/// Creates a `AppActorPackage` with raw values for testing (no real StoreKit Product needed).
private func makePackage(
    id: String = "off_monthly",
    packageType: AppActorPackageType = .monthly,
    displayName: String = "Monthly",
    position: Int? = 0,
    productId: String = "com.app.monthly",
    productName: String = "Test Product",
    localizedPriceString: String = "$9.99",
    price: Decimal = 9.99,
    productType: String = "subscription"
) -> AppActorPackage {
    AppActorPackage(
        id: id,
        packageType: packageType,
        customTypeIdentifier: nil,
        productId: productId,
        localizedPriceString: localizedPriceString,
        product: nil,
        displayName: displayName,
        metadata: nil,
        position: position,
        price: price,
        currencyCode: "USD",
        productType: productType,
        productName: productName,
        productDescription: "Description for \(productId)",
        subscriptionPeriod: nil,
        introductoryOffer: nil,
        storeProduct: nil
    )
}

/// Creates a simple `OfferingsResponseDTO` for testing.
private func makeDTO(
    offeringId: String = "default",
    packageId: String = "pkg_monthly",
    productIds: [String] = ["com.app.monthly"],
    isCurrent: Bool = true,
    productEntitlements: [String: [String]]? = nil
) -> AppActorOfferingsResponseDTO {
    let products = productIds.map {
        AppActorProductRefDTO(id: nil, storeProductId: $0, productType: "auto_renewable", displayName: nil)
    }
    let package = AppActorPackageDTO(
        id: packageId, packageType: "monthly", displayName: "Monthly",
        position: 0, isActive: true, metadata: nil, products: products
    )
    let offering = AppActorOfferingDTO(
        id: offeringId, lookupKey: offeringId, displayName: offeringId.capitalized,
        isCurrent: isCurrent, metadata: nil, packages: [package]
    )
    return AppActorOfferingsResponseDTO(
        currentOffering: isCurrent ? offering : nil,
        offerings: [offering],
        productEntitlements: productEntitlements
    )
}

// MARK: - Sendable Date Provider

/// Thread-safe mutable date provider for TTL testing.
private final class MockDateProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ date: Date = Date()) { _now = date }

    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
        set { lock.lock(); defer { lock.unlock() }; _now = newValue }
    }

    func advance(by interval: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        _now = _now.addingTimeInterval(interval)
    }
}

// MARK: - Tests

final class OfferingsManagerTests: XCTestCase {

    private var client: MockPaymentClient!
    private var fetcher: MockStoreKitProductFetcher!
    private var cacheDir: URL!
    private var etagManager: AppActorETagManager!

    override func setUp() {
        super.setUp()
        client = MockPaymentClient()
        fetcher = MockStoreKitProductFetcher()

        // Isolated temp dir for disk cache tests
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("appactor_test_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        etagManager = AppActorETagManager(diskStore: AppActorCacheDiskStore(directory: cacheDir))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: cacheDir)
        super.tearDown()
    }

    // MARK: - Empty Offerings

    func testEmptyOfferingsReturnsEmptyResult() async throws {
        client.getOfferingsHandler = { _ in
            .fresh(
                AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
                eTag: nil,
                requestId: "req_1",
                signatureVerified: false
            )
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )
        let result = try await manager.getOfferings()

        XCTAssertNil(result.current)
        XCTAssertTrue(result.all.isEmpty)
        // StoreKit should not be called for empty offerings
        XCTAssertEqual(fetcher.fetchCalls.count, 0)
    }

    func testStoreKitProductLookupUsesInjectedFetcher() async throws {
        fetcher.fetchHandler = { _ in [:] }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        let product = try await manager.storeKitProduct(for: "com.app.monthly")

        XCTAssertNil(product)
        XCTAssertEqual(fetcher.fetchCalls, [Set(["com.app.monthly"])])
    }

    // MARK: - All Products Missing -> Graceful Degradation

    func testAllProductsMissingThrowsError() async throws {
        let dto = makeDTO(
            productIds: ["com.app.missing"],
            productEntitlements: ["com.app.missing": ["premium"]]
        )

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_missing", signatureVerified: false)
        }
        fetcher.fetchHandler = { _ in [:] } // Return empty -- no StoreKit products

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // Should throw storeKitProductsMissing when ALL products are missing
        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .storeKitProductsMissing)
            XCTAssertTrue(error.message?.contains("com.app.missing") == true)
        }
    }

    func testStoreKitFetchFailureReturnsEmptyOfferings() async throws {
        let dto = makeDTO(productIds: ["com.app.monthly"])

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_sk_fail", signatureVerified: false)
        }
        // StoreKit fetch itself throws (e.g. StoreKit unavailable)
        fetcher.fetchHandler = { _ in throw URLError(.notConnectedToInternet) }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // StoreKit fetch error should propagate (this is a hard failure, not "missing products")
        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected error when StoreKit fetch throws")
        } catch {
            // Expected -- StoreKit unavailable is a real error
            XCTAssertTrue(error is URLError)
        }
    }

    func testBootstrapPrefetchDoesNotTriggerSecondApiRequestWhileStoreKitIsStillRunning() async throws {
        let dto = makeDTO(productIds: ["com.app.monthly"])
        let started = expectation(description: "StoreKit fetch started")

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: "hash_prefetch", requestId: "req_prefetch", signatureVerified: false)
        }
        fetcher.fetchHandler = { _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 300_000_000)
            return [:]
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        await manager.prefetchForBootstrap()
        await fulfillment(of: [started], timeout: 1.0)

        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .storeKitProductsMissing)
        }

        XCTAssertEqual(client.getOfferingsCallCount, 1,
                       "getOfferings() should await the in-flight enrichment started by bootstrap instead of triggering a second API request")
    }

    func testBootstrapPrefetchOfflineDiskCacheDoesNotBlockOnStoreKit() async throws {
        let dto = makeDTO(productIds: ["com.app.monthly"])
        let started = expectation(description: "StoreKit fetch started from disk cache")

        let payload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )
        await etagManager.storeFresh(payload, for: .offerings, eTag: "disk_hash")

        client.getOfferingsHandler = { _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        fetcher.fetchHandler = { _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 300_000_000)
            return [:]
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        let start = Date()
        await manager.prefetchForBootstrap()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 0.1,
                          "Bootstrap prefetch should not wait for StoreKit enrichment when warming from disk cache offline")

        await fulfillment(of: [started], timeout: 1.0)

        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .storeKitProductsMissing)
        }

        XCTAssertEqual(client.getOfferingsCallCount, 1,
                       "The explicit offerings() call should reuse the warmed disk-cache enrichment instead of issuing a second API request")
    }

    func testAllProductsMissingLogsErrorAndThrows() async throws {
        let dto = makeDTO(productIds: ["com.app.missing1", "com.app.missing2"])

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_log", signatureVerified: false)
        }
        fetcher.fetchHandler = { _ in [:] }

        let capturedErrors = LockedLogCollector()
        AppActorLogger.level = .debug
        AppActorLogger.testSink = { level, message in
            if level == "error" {
                capturedErrors.append(level: level, message: message)
            }
        }
        defer {
            AppActorLogger.testSink = nil
            AppActorLogger.level = .info
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .storeKitProductsMissing)
        }

        let allMissingLog = capturedErrors.snapshot().map(\.message).first { $0.contains("All StoreKit products missing") }
        XCTAssertNotNil(allMissingLog, "Should log error when all products missing")
        XCTAssertTrue(allMissingLog?.contains("com.app.missing1") == true)
        XCTAssertTrue(allMissingLog?.contains("com.app.missing2") == true)
    }

    // MARK: - Bulk SK2 Fetch Assertion (called once with all IDs)

    func testBulkFetchCalledOnceWithAllIds() async throws {
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [
                AppActorOfferingDTO(
                    id: "o1", lookupKey: "o1", displayName: "O1",
                    isCurrent: true, metadata: nil,
                    packages: [
                        AppActorPackageDTO(
                            id: nil, packageType: "monthly", displayName: "Monthly",
                            position: 0, isActive: true, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)
                            ]
                        )
                    ]
                ),
                AppActorOfferingDTO(
                    id: "o2", lookupKey: "o2", displayName: "O2",
                    isCurrent: false, metadata: nil,
                    packages: [
                        AppActorPackageDTO(
                            id: nil, packageType: "annual", displayName: "Annual",
                            position: 0, isActive: true, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.annual", productType: "auto_renewable", displayName: nil)
                            ]
                        )
                    ]
                )
            ]
        )

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_bulk", signatureVerified: false)
        }
        // Return empty -- all products missing. Now throws storeKitProductsMissing.
        fetcher.fetchHandler = { _ in [:] }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch {
            // Expected — all products missing throws
        }

        XCTAssertEqual(fetcher.fetchCalls.count, 1, "StoreKit fetch should be called exactly once")
        XCTAssertEqual(fetcher.fetchCalls[0], Set(["com.app.monthly", "com.app.annual"]))
    }

    // MARK: - Cache TTL / Fetch Policy

    func testCacheFreshSkipsNetwork() async throws {
        let emptyDto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            return .fresh(emptyDto, eTag: nil, requestId: "req_\(networkCalls)", signatureVerified: false)
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        // First call -- hits network
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1)

        // Second call 1 minute later (within 5-min TTL)
        clock.advance(by: 60)
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1, "Fresh cache should skip network")

        // Third call 6 minutes after first (past TTL) -- default policy waits for fresh data
        clock.advance(by: 5 * 60)
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 2, "Default .freshIfStale policy should fetch again once cache is stale")
    }

    func testReturnCachedThenRefreshReturnsStaleImmediately() async throws {
        let emptyDto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            if networkCalls == 1 {
                return .fresh(emptyDto, eTag: nil, requestId: "req_1", signatureVerified: false)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            return .fresh(emptyDto, eTag: nil, requestId: "req_2", signatureVerified: false)
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1)

        clock.advance(by: 10 * 60)
        let start = Date()
        _ = try await manager.getOfferings(fetchPolicy: .returnCachedThenRefresh)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 0.1, "SWR policy should return stale cache without waiting for revalidation")

        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(networkCalls, 2, "Background revalidation should still happen after returning stale cache")
    }

    func testCacheOnlyThrowsWhenNoSuitableCacheExists() async {
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        do {
            _ = try await manager.getOfferings(fetchPolicy: .cacheOnly)
            XCTFail("Expected cache-only miss to throw")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
            XCTAssertEqual(error.code, "OFFERINGS_CACHE_MISS")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCacheOnlyRejectsWrongLocaleDiskCache() async {
        let dto = makeDTO(offeringId: "wrong-locale")
        let payload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: ["fr-FR"]
        )
        await etagManager.storeFresh(payload, for: .offerings, eTag: "fr_hash")

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        do {
            _ = try await manager.getOfferings(fetchPolicy: .cacheOnly)
            XCTFail("Expected locale-mismatched cache to be rejected")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .validation)
            XCTAssertEqual(error.code, "OFFERINGS_CACHE_MISS")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Single-Flight (N Calls -> 1 Network)

    func testSingleFlightCoalescing() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            // Simulate network delay
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
            return .fresh(dto, eTag: nil, requestId: "req_\(networkCalls)", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // Launch 5 concurrent calls (no cache exists yet, all hit network path)
        async let r1 = manager.getOfferings()
        async let r2 = manager.getOfferings()
        async let r3 = manager.getOfferings()
        async let r4 = manager.getOfferings()
        async let r5 = manager.getOfferings()

        let results = try await [r1, r2, r3, r4, r5]

        // All 5 should return the same result
        for result in results {
            XCTAssertTrue(result.all.isEmpty)
        }

        // But network was only called once (single-flight)
        XCTAssertEqual(networkCalls, 1, "Concurrent calls should coalesce into 1 network request")
    }

    // MARK: - requestId Tracking

    func testRequestIdTracked() async throws {
        client.getOfferingsHandler = { _ in
            .fresh(
                AppActorOfferingsResponseDTO(currentOffering: nil, offerings: []),
                eTag: nil,
                requestId: "req_offerings_42",
                signatureVerified: false
            )
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        _ = try await manager.getOfferings()
        let rid = await manager.requestId
        XCTAssertEqual(rid, "req_offerings_42")
    }

    func testLoadFromDiskCacheStoresOfflineCatalogWithMatchingVerification() async throws {
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [],
            productEntitlements: ["com.app.monthly": ["premium"]]
        )
        let payload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )
        let manager = AppActorOfferingsManager(
            client: client,
            productFetcher: fetcher,
            etagManager: etagManager
        )

        await etagManager.storeFresh(payload, for: .offerings, eTag: "etag_unsigned", verified: false)
        _ = await manager.loadFromDiskCache()

        let unsignedCatalog = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog)
        XCTAssertEqual(unsignedCatalog?.verification, .notRequested)

        await etagManager.clear(.offlineProductCatalog)
        await etagManager.storeFresh(payload, for: .offerings, eTag: "etag_verified", verified: true)
        _ = await manager.loadFromDiskCache()

        let verifiedCatalog = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog)
        XCTAssertEqual(verifiedCatalog?.verification, .verified)
    }

    func testCurrentOneTimeProductKindFallsBackToCachedOfferingsPayload() async {
        let lifetimeProduct = AppActorProductRefDTO(
            id: nil,
            storeProductId: "com.app.lifetime",
            productType: "non_consumable",
            displayName: nil
        )
        let lifetimePackage = AppActorPackageDTO(
            id: nil,
            packageType: "lifetime",
            displayName: "Lifetime",
            position: 0,
            isActive: true,
            metadata: nil,
            products: [lifetimeProduct]
        )
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [
                AppActorOfferingDTO(
                    id: "default",
                    lookupKey: "default",
                    displayName: "Default",
                    isCurrent: true,
                    metadata: nil,
                    packages: [lifetimePackage]
                )
            ],
            productEntitlements: [:]
        )
        let payload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )
        await etagManager.storeFresh(payload, for: .offerings, eTag: "hash_one_time", verified: false)

        let manager = AppActorOfferingsManager(
            client: client,
            productFetcher: fetcher,
            etagManager: etagManager
        )

        let kind = await manager.currentOneTimeProductKind(productId: "com.app.lifetime")
        XCTAssertEqual(kind, .nonConsumable)
    }

    func testServerFilteredSingleProductContractRemainsStable() {
        let product = AppActorProductRefDTO(
            id: "prod_ios_monthly",
            storeProductId: "com.app.ios.monthly",
            productType: "subscription",
            displayName: "iOS Monthly"
        )
        let package = AppActorPackageDTO(
            id: "pkg_monthly",
            packageType: "monthly",
            displayName: "Monthly",
            position: 0,
            isActive: true,
            metadata: nil,
            tokenAmount: 120,
            products: [product]
        )
        let offering = AppActorOfferingDTO(
            id: "off_main",
            lookupKey: "main",
            displayName: "Main",
            isCurrent: true,
            metadata: nil,
            packages: [package]
        )
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: offering,
            offerings: [offering],
            productEntitlements: ["com.app.ios.monthly": ["premium"]]
        )

        XCTAssertEqual(dto.currentOffering?.lookupKey, "main")
        XCTAssertEqual(dto.offerings.count, 1)
        XCTAssertEqual(dto.offerings[0].packages.count, 1)
        XCTAssertEqual(dto.offerings[0].packages[0].products.count, 1)
        XCTAssertEqual(dto.offerings[0].packages[0].products[0].storeProductId, "com.app.ios.monthly")
        XCTAssertEqual(dto.allStoreProductIds, Set(["com.app.ios.monthly"]))
        XCTAssertEqual(dto.productEntitlements?["com.app.ios.monthly"], ["premium"])
    }

    // MARK: - Disk Cache (Save + Load)

    func testDiskCacheSaveAndLoad() async throws {
        let dto = makeDTO(offeringId: "cached", productIds: ["com.app.cached"])

        // Save to disk via etagManager
        await etagManager.storeFresh(dto, for: .offerings, eTag: nil)

        // Load from disk via etagManager
        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.value.offerings.count, 1)
        XCTAssertEqual(entry?.value.offerings[0].id, "cached")
        XCTAssertEqual(entry?.value.offerings[0].packages[0].products[0].storeProductId, "com.app.cached")
    }

    func testDiskCacheClear() async {
        let dto = makeDTO()
        await etagManager.storeFresh(dto, for: .offerings, eTag: nil)
        let afterSave = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(afterSave)

        await etagManager.clear(.offerings)
        let afterClear = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNil(afterClear)
    }

    // MARK: - Missing Products -> Drop Package

    func testMissingProductsThrowsWhenAllMissing() async throws {
        // Two products: neither will be found by StoreKit
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [
                AppActorOfferingDTO(
                    id: "default", lookupKey: "default", displayName: "Default",
                    isCurrent: true, metadata: nil,
                    packages: [
                        AppActorPackageDTO(
                            id: nil, packageType: "monthly", displayName: "Monthly",
                            position: 0, isActive: true, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.found", productType: "auto_renewable", displayName: nil)
                            ]
                        ),
                        AppActorPackageDTO(
                            id: nil, packageType: "annual", displayName: "Annual",
                            position: 1, isActive: true, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.notfound", productType: "auto_renewable", displayName: nil)
                            ]
                        )
                    ]
                )
            ]
        )

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_partial", signatureVerified: false)
        }

        fetcher.fetchHandler = { ids in
            XCTAssertEqual(ids, Set(["com.app.found", "com.app.notfound"]))
            return [:] // No real products
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // All products missing -> now throws storeKitProductsMissing
        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch let error as AppActorError {
            XCTAssertEqual(error.kind, .storeKitProductsMissing)
        }
    }

    // MARK: - Inactive Packages Skipped

    func testInactivePackagesSkipped() async throws {
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [
                AppActorOfferingDTO(
                    id: "default", lookupKey: "default", displayName: "Default",
                    isCurrent: true, metadata: nil,
                    packages: [
                        AppActorPackageDTO(
                            id: nil, packageType: "monthly", displayName: "Monthly",
                            position: 0, isActive: true, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)
                            ]
                        ),
                        AppActorPackageDTO(
                            id: nil, packageType: "legacy", displayName: "Legacy",
                            position: 1, isActive: false, metadata: nil,
                            products: [
                                AppActorProductRefDTO(id: nil, storeProductId: "com.app.legacy", productType: "auto_renewable", displayName: nil)
                            ]
                        )
                    ]
                )
            ]
        )

        // Even though both product IDs are extracted from the DTO,
        // the enrichment pipeline should skip the inactive package.
        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_inactive", signatureVerified: false)
        }
        fetcher.fetchHandler = { _ in [:] }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // All products missing -> now throws storeKitProductsMissing
        do {
            _ = try await manager.getOfferings()
            XCTFail("Expected storeKitProductsMissing error")
        } catch {
            // Expected — all products missing throws
        }

        // The DTO extraction includes ALL product IDs (active and inactive)
        XCTAssertEqual(fetcher.fetchCalls.count, 1)
        XCTAssertEqual(fetcher.fetchCalls[0], Set(["com.app.monthly", "com.app.legacy"]))
    }

    // MARK: - Background Mode TTL

    func testBackgroundModeLongerTTL() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            return .fresh(dto, eTag: nil, requestId: "req_\(networkCalls)", signatureVerified: false)
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1)

        // Switch to background mode
        await manager.setBackground(true)

        // 6 minutes later (past foreground TTL, within background TTL)
        clock.advance(by: 6 * 60)
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1, "Background TTL (24h) should keep cache fresh at 6 min")

        // 25 hours later (past background TTL) -- default policy waits for fresh data
        clock.advance(by: 25 * 60 * 60)
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 2, "Default .freshIfStale policy should refetch once background TTL expires")
    }

    // MARK: - Foreground/Background TTL Toggle

    func testForegroundBackgroundTTLToggle() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            return .fresh(dto, eTag: nil, requestId: "req_\(networkCalls)", signatureVerified: false)
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        // Initial fetch in foreground
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1)

        // Switch to background
        await manager.setBackground(true)

        // 10 minutes later (past foreground 5m, within background 24h) -- still cached
        clock.advance(by: 10 * 60)
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 1, "Background TTL should keep cache fresh at 10 min")

        // Switch back to foreground
        await manager.setBackground(false)

        // Same 10-minute-old cache is now stale for foreground TTL (5m) -- default policy waits for fresh data
        _ = try await manager.getOfferings()
        XCTAssertEqual(networkCalls, 2, "Switching back to foreground should make stale cache fetch fresh data")
    }

    // MARK: - AppActorOfferings Model

    func testOfferingsModelLookup() {
        let offering1 = AppActorOffering(
            id: "o1", displayName: "Premium", isCurrent: true,
            lookupKey: "premium", metadata: nil, packages: []
        )
        let offering2 = AppActorOffering(
            id: "o2", displayName: "Basic", isCurrent: false,
            lookupKey: "basic", metadata: nil, packages: []
        )

        let offerings = AppActorOfferings(
            current: offering1,
            all: ["o1": offering1, "o2": offering2],
            productEntitlements: [:]
        )

        XCTAssertEqual(offerings.current?.id, "o1")
        XCTAssertEqual(offerings.offering(id: "o2")?.displayName, "Basic")
        XCTAssertEqual(offerings.offering("premium")?.id, "o1")
        XCTAssertNil(offerings.offering(id: "nonexistent"))
        XCTAssertNil(offerings.offering("nonexistent"))
    }

    // MARK: - AppActorPackage Quick Access

    func testOfferingQuickAccess() {
        let monthly = makePackage(
            id: "o1_monthly", packageType: .monthly, displayName: "Monthly", position: 0
        )
        let annual = makePackage(
            id: "o1_annual", packageType: .annual, displayName: "Annual", position: 1
        )
        let weekly = makePackage(
            id: "o1_weekly", packageType: .weekly, displayName: "Weekly", position: 2
        )
        let lifetime = makePackage(
            id: "o1_lifetime", packageType: .lifetime, displayName: "Lifetime", position: 3
        )

        let offering = AppActorOffering(
            id: "o1", displayName: "Offering", isCurrent: true,
            lookupKey: "o1", metadata: nil,
            packages: [monthly, annual, weekly, lifetime]
        )

        XCTAssertEqual(offering.monthly?.id, "o1_monthly")
        XCTAssertEqual(offering.annual?.id, "o1_annual")
        XCTAssertEqual(offering.weekly?.id, "o1_weekly")
        XCTAssertEqual(offering.lifetime?.id, "o1_lifetime")
    }

    // MARK: - AppActorPackage Product Data

    func testPackageProductData() {
        let pkg = makePackage(
            id: "off_test",
            productId: "com.app.test",
            productName: "Test",
            localizedPriceString: "$4.99",
            price: Decimal(string: "4.99")!,
            productType: "subscription"
        )

        XCTAssertEqual(pkg.productId, "com.app.test")
        XCTAssertEqual(pkg.productName, "Test")
        XCTAssertEqual(pkg.price, Decimal(string: "4.99")!)
        XCTAssertEqual(pkg.localizedPriceString, "$4.99")
        XCTAssertEqual(pkg.currencyCode, "USD")
        XCTAssertEqual(pkg.productType, "subscription")
        XCTAssertEqual(pkg.store, .appStore)
        XCTAssertEqual(pkg.storeProductId, "com.app.test")
        XCTAssertNil(pkg.basePlanId)
        XCTAssertNil(pkg.offerId)
    }

    func testPackageEquality() {
        let a = makePackage(id: "off_same", productName: "A", price: 1.99)
        let b = makePackage(id: "off_same", productName: "B", price: 2.99)
        let c = makePackage(id: "off_different")

        XCTAssertEqual(a, b, "Equality is by ID only")
        XCTAssertNotEqual(a, c)
        XCTAssertEqual(a.hashValue, b.hashValue)
    }

    // MARK: - ETag Manager Round-Trip

    func testETagManagerRoundTrip() async throws {
        let dto = makeDTO(offeringId: "test_cache")

        // Store with eTag
        await etagManager.storeFresh(dto, for: .offerings, eTag: "hash_v1")

        // Retrieve and verify
        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.value.offerings.count, 1)
        XCTAssertEqual(entry?.value.offerings[0].id, "test_cache")
        XCTAssertNotNil(entry?.cachedAt)
        XCTAssertEqual(entry?.eTag, "hash_v1")
    }

    // MARK: - productEntitlements Passthrough

    func testProductEntitlementsPassthrough() async throws {
        let dto = makeDTO(
            productIds: ["com.app.monthly"],
            productEntitlements: ["com.app.monthly": ["premium"]]
        )

        client.getOfferingsHandler = { _ in
            .fresh(dto, eTag: nil, requestId: "req_pe", signatureVerified: false)
        }
        // StoreKit returns empty (no real products) -> will throw, but we test disk cache passthrough
        fetcher.fetchHandler = { _ in [:] }

        // Save DTO to disk cache manually to test load path
        await etagManager.storeFresh(dto, for: .offerings, eTag: nil)

        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.value.productEntitlements?["com.app.monthly"], ["premium"])
    }

    // MARK: - Conditional Caching (ETag / 304)

    func testFreshResponseSavesETagAndCache() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        client.getOfferingsHandler = { eTag in
            XCTAssertNil(eTag, "First call should have no eTag")
            return .fresh(dto, eTag: "offerings_hash_v1", requestId: "req_1", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )
        _ = try await manager.getOfferings()

        // Verify eTag saved to disk cache
        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.eTag, "offerings_hash_v1")
    }

    func test304ReturnsCacheAndUpdatesFetchedAt() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var callCount = 0
        client.getOfferingsHandler = { eTag in
            callCount += 1
            if callCount == 1 {
                return .fresh(dto, eTag: "hash_v1", requestId: "req_1", signatureVerified: false)
            }
            XCTAssertEqual(eTag, "hash_v1", "Second call should send cached eTag")
            return .notModified(eTag: "hash_v1", requestId: "req_304")
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        // First call -- fresh 200
        let first = try await manager.getOfferings()
        XCTAssertEqual(callCount, 1)

        let entryAfterFirst = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        let firstCachedAt = entryAfterFirst!.cachedAt

        // Advance past TTL to trigger a new fetch
        clock.advance(by: 10 * 60) // 10 min -- past foreground TTL
        // Clear in-memory cache to force network path
        await manager.clearCache()
        // Re-save disk cache so the manager can load eTag from it
        let cachedPayload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )
        await etagManager.storeFresh(cachedPayload, for: .offerings, eTag: "hash_v1")

        // Second call -- 304
        let second = try await manager.getOfferings()
        XCTAssertEqual(callCount, 2)

        // Should return same offerings
        XCTAssertEqual(first.all.count, second.all.count)

        // fetchedAt should be updated
        let entryAfterSecond = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entryAfterSecond)
        XCTAssertGreaterThan(entryAfterSecond!.cachedAt, firstCachedAt)
        XCTAssertEqual(entryAfterSecond?.eTag, "hash_v1")
    }

    func test304CacheMissRetriesWithoutETag() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var callCount = 0
        client.getOfferingsHandler = { eTag in
            callCount += 1
            if callCount == 1 {
                // First call returns 304 but cache is empty
                return .notModified(eTag: "hash_v1", requestId: "req_304")
            }
            // Retry without eTag should get fresh data
            XCTAssertNil(eTag, "Retry after 304 cache-miss should NOT send eTag")
            return .fresh(dto, eTag: "repaired_hash", requestId: "req_200_repair", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        // No disk cache -- 304 should trigger retry
        let result = try await manager.getOfferings()
        XCTAssertEqual(callCount, 2, "Should retry after 304 cache miss")
        XCTAssertNotNil(result)

        // Cache should be repaired with new eTag
        let entry = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.eTag, "repaired_hash")
    }

    func testConditionalDedupCoalescing() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var networkCalls = 0
        client.getOfferingsHandler = { _ in
            networkCalls += 1
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
            return .fresh(dto, eTag: "hash_dedup", requestId: "req_\(networkCalls)", signatureVerified: false)
        }

        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager
        )

        async let r1 = manager.getOfferings()
        async let r2 = manager.getOfferings()

        _ = try await [r1, r2]
        XCTAssertEqual(networkCalls, 1, "Concurrent calls should coalesce into 1 HTTP request")
    }

    func test304KeepsETagFromServer() async throws {
        let dto = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])

        var callCount = 0
        client.getOfferingsHandler = { eTag in
            callCount += 1
            if callCount == 1 {
                return .fresh(dto, eTag: "hash_v1", requestId: "req_1", signatureVerified: false)
            }
            // Server rotates eTag on 304
            return .notModified(eTag: "hash_v2_rotated", requestId: "req_304")
        }

        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager,
            dateProvider: { clock.now }
        )

        // First call -- fresh 200
        _ = try await manager.getOfferings()
        let entryV1 = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertEqual(entryV1?.eTag, "hash_v1")

        // Advance past TTL and clear in-memory to force network
        clock.advance(by: 10 * 60)
        await manager.clearCache()
        let cachedPayload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )
        await etagManager.storeFresh(cachedPayload, for: .offerings, eTag: "hash_v1")

        // Second call -- 304 with rotated eTag
        _ = try await manager.getOfferings()

        // SDK should store the new eTag from the 304
        let entryV2 = await etagManager.cached(AppActorOfferingsResponseDTO.self, for: .offerings)
        XCTAssertEqual(entryV2?.eTag, "hash_v2_rotated", "SDK should store eTag from 304 response")
    }

    // MARK: - I-E11c: A 304 confirms memory only for the ETag it was built from

    func test304AfterFailedEnrichmentEnrichesTheNewPayloadInsteadOfServingTheOldOne() async throws {
        let oldDTO = AppActorOfferingsResponseDTO(currentOffering: nil, offerings: [])
        let newDTO = makeDTO(productIds: ["com.app.new"])
        var sentETags: [String?] = []
        client.getOfferingsHandler = { eTag in
            sentETags.append(eTag)
            switch sentETags.count {
            case 1: return .fresh(oldDTO, eTag: "e0", requestId: nil, signatureVerified: false)
            case 2: return .fresh(newDTO, eTag: "e1", requestId: nil, signatureVerified: false)
            default: return .notModified(eTag: "e1", requestId: nil)
            }
        }
        fetcher.fetchHandler = { _ in throw URLError(.notConnectedToInternet) }
        let clock = MockDateProvider()
        let manager = AppActorOfferingsManager(
            client: client, productFetcher: fetcher, etagManager: etagManager, dateProvider: { clock.now }
        )

        _ = try await manager.getOfferings()
        clock.advance(by: 10 * 60)
        do {
            _ = try await manager.getOfferings()
            XCTFail("The new payload's enrichment fails")
        } catch {}
        clock.advance(by: 10 * 60)
        do {
            _ = try await manager.getOfferings()
            XCTFail("The 304 confirms the new payload, whose enrichment still fails; the old offerings are not served")
        } catch {}

        XCTAssertEqual(sentETags, [nil, "e0", "e1"])
        XCTAssertEqual(fetcher.fetchCalls.last, ["com.app.new"])
    }

    // MARK: - I-S4-6: A fresh 200 refreshes the offline product catalog

    func testFreshResponseStoresTheOfflineProductCatalog() async throws {
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: nil, offerings: [], productEntitlements: ["com.app.monthly": ["premium"]]
        )
        client.getOfferingsHandler = { _ in .fresh(dto, eTag: "e1", requestId: nil, signatureVerified: true) }
        let manager = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)

        _ = try await manager.getOfferings()

        let catalog = await etagManager.cached(AppActorOfflineProductCatalog.self, for: .offlineProductCatalog)
        XCTAssertEqual(catalog?.value.productEntitlements, ["com.app.monthly": ["premium"]])
        XCTAssertEqual(catalog?.verification, .verified)
    }

    // MARK: - Package lookupKey Propagation, Disk Cache Round-Trip & Legacy Cache Upgrade

    func testBuildOfferingsPropagatesPackageLookupKeyAndEnforcesStrictLookup() throws {
        let apiJSON = """
        {
            "currentOffering": {
                "id": "off_main",
                "lookupKey": "default",
                "displayName": "Default",
                "isCurrent": true,
                "metadata": null,
                "packages": []
            },
            "offerings": [
                {
                    "id": "off_main",
                    "lookupKey": "default",
                    "displayName": "Default",
                    "isCurrent": true,
                    "metadata": null,
                    "packages": [
                        {
                            "id": "pkg_1",
                            "packageType": "monthly",
                            "lookupKey": "pro_monthly",
                            "displayName": "Monthly",
                            "position": 0,
                            "isActive": true,
                            "products": [
                                {"store": "app_store", "productId": "com.app.monthly", "storeProductId": "com.app.monthly", "productType": "subscription"}
                            ]
                        },
                        {
                            "id": "pkg_2",
                            "packageType": "annual",
                            "lookupKey": "  pro_annual  ",
                            "displayName": "Annual",
                            "position": 1,
                            "isActive": true,
                            "products": [
                                {"store": "app_store", "productId": "com.app.annual", "storeProductId": "com.app.annual", "productType": "subscription"}
                            ]
                        },
                        {
                            "id": "pkg_3",
                            "packageType": "lifetime",
                            "lookupKey": null,
                            "displayName": "Lifetime",
                            "position": 2,
                            "isActive": true,
                            "products": [
                                {"store": "app_store", "productId": "com.app.lifetime", "storeProductId": "com.app.lifetime", "productType": "non_consumable"}
                            ]
                        },
                        {
                            "id": "pkg_4",
                            "packageType": "weekly",
                            "lookupKey": "   ",
                            "displayName": "Weekly",
                            "position": 3,
                            "isActive": true,
                            "products": [
                                {"store": "app_store", "productId": "com.app.weekly", "storeProductId": "com.app.weekly", "productType": "subscription"}
                            ]
                        }
                    ]
                }
            ]
        }
        """.data(using: .utf8)!

        let dto = try JSONDecoder().decode(AppActorOfferingsResponseDTO.self, from: apiJSON)
        let offerings = AppActorOfferingsManager.buildOfferings(
            from: dto,
            products: [
                "com.app.monthly": .init(displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Monthly", description: "Monthly"),
                "com.app.annual": .init(displayPrice: "$79.99", price: 79.99, currencyCode: "USD", displayName: "Annual", description: "Annual"),
                "com.app.lifetime": .init(displayPrice: "$199.99", price: 199.99, currencyCode: "USD", displayName: "Lifetime", description: "Lifetime"),
                "com.app.weekly": .init(displayPrice: "$2.99", price: 2.99, currencyCode: "USD", displayName: "Weekly", description: "Weekly"),
            ],
            verification: .verified
        )

        let current = try XCTUnwrap(offerings.current)
        XCTAssertEqual(current.packages.count, 4)
        XCTAssertEqual(current.packages[0].lookupKey, "pro_monthly")
        XCTAssertEqual(current.packages[1].lookupKey, "pro_annual")
        XCTAssertNil(current.packages[2].lookupKey)
        XCTAssertNil(current.packages[3].lookupKey)

        // Exact lookup succeeds
        XCTAssertEqual(current.package(lookupKey: "pro_monthly")?.id, "pkg_1")
        XCTAssertEqual(current.package(lookupKey: "pro_annual")?.id, "pkg_2")

        // Missing, blank, id, packageType, productId, or wrong-case lookups return nil without fallback
        XCTAssertNil(current.package(lookupKey: "monthly"))
        XCTAssertNil(current.package(lookupKey: "lifetime"))
        XCTAssertNil(current.package(lookupKey: "weekly"))
        XCTAssertNil(current.package(lookupKey: "pkg_1"))
        XCTAssertNil(current.package(lookupKey: "com.app.monthly"))
        XCTAssertNil(current.package(lookupKey: "PRO_MONTHLY"))
        XCTAssertNil(current.package(lookupKey: ""))
        XCTAssertNil(current.package(lookupKey: "   "))
        XCTAssertNil(current.package(lookupKey: "nonexistent"))
    }

    func testDiskCacheRoundTripPreservesPackageLookupKeyAndSchemaVersion() async throws {
        let monthly = AppActorPackageDTO(
            id: "pkg_monthly",
            packageType: "monthly",
            lookupKey: "pro_monthly",
            displayName: "Monthly",
            position: 0,
            isActive: true,
            metadata: nil,
            products: [
                AppActorProductRefDTO(id: nil, storeProductId: "com.app.monthly", productType: "auto_renewable", displayName: nil)
            ]
        )
        let keylessAnnual = AppActorPackageDTO(
            id: "pkg_annual",
            packageType: "annual",
            lookupKey: nil,
            displayName: "Annual",
            position: 1,
            isActive: true,
            metadata: nil,
            products: [
                AppActorProductRefDTO(id: nil, storeProductId: "com.app.annual", productType: "auto_renewable", displayName: nil)
            ]
        )
        let offering = AppActorOfferingDTO(
            id: "off_main",
            lookupKey: "default",
            displayName: "Default",
            isCurrent: true,
            metadata: nil,
            packages: [monthly, keylessAnnual]
        )
        let dto = AppActorOfferingsResponseDTO(
            currentOffering: offering,
            offerings: [offering],
            productEntitlements: ["com.app.monthly": ["premium"]]
        )
        let payload = AppActorOfferingsManager.CachedPayload(
            dto: dto,
            preferredLocales: Locale.preferredLanguages
        )

        await etagManager.storeFresh(payload, for: .offerings, eTag: "etag_v2", verified: true)

        // Reload via a fresh disk store pointing at the same directory (simulating cold launch)
        let coldStartETagManager = AppActorETagManager(
            diskStore: AppActorCacheDiskStore(directory: cacheDir)
        )
        let loaded = await coldStartETagManager.cached(
            AppActorOfferingsManager.CachedPayload.self,
            for: .offerings,
            clearOnDecodeFailure: true
        )

        let entry = try XCTUnwrap(loaded)
        XCTAssertEqual(entry.value.schemaVersion, AppActorOfferingsManager.CachedPayload.currentSchemaVersion)
        XCTAssertEqual(entry.eTag, "etag_v2")
        XCTAssertEqual(entry.value.dto.offerings[0].packages[0].lookupKey, "pro_monthly")
        XCTAssertNil(entry.value.dto.offerings[0].packages[1].lookupKey)

        let enriched = AppActorOfferingsManager.buildOfferings(
            from: entry.value.dto,
            products: [
                "com.app.monthly": .init(displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Monthly", description: "Monthly"),
                "com.app.annual": .init(displayPrice: "$79.99", price: 79.99, currencyCode: "USD", displayName: "Annual", description: "Annual"),
            ],
            verification: entry.verification
        )
        XCTAssertEqual(enriched.current?.package(lookupKey: "pro_monthly")?.id, "pkg_monthly")
        XCTAssertNil(enriched.current?.package(lookupKey: "annual"))
    }

    func testLegacyPreBumpKeylessDiskCacheIsDiscardedAndNeverServed() async throws {
        // Realistic pre-bump (v0.2.1) offerings cache payload:
        // flat CachedPayload with preferredLocales, NO schemaVersion, and NO lookupKey on packages.
        let localesJSON = try String(
            data: JSONEncoder().encode(Locale.preferredLanguages),
            encoding: .utf8
        )!
        let legacyPayloadJSON = """
        {
            "currentOffering": {
                "id": "off_legacy",
                "lookupKey": "default",
                "displayName": "Legacy Default",
                "isCurrent": true,
                "metadata": null,
                "packages": [
                    {
                        "id": "pkg_legacy_monthly",
                        "packageType": "monthly",
                        "displayName": "Monthly",
                        "position": 0,
                        "isActive": true,
                        "metadata": null,
                        "products": [
                            {"store": "app_store", "productId": "com.app.monthly", "storeProductId": "com.app.monthly", "productType": "auto_renewable"}
                        ]
                    }
                ]
            },
            "offerings": [
                {
                    "id": "off_legacy",
                    "lookupKey": "default",
                    "displayName": "Legacy Default",
                    "isCurrent": true,
                    "metadata": null,
                    "packages": [
                        {
                            "id": "pkg_legacy_monthly",
                            "packageType": "monthly",
                            "displayName": "Monthly",
                            "position": 0,
                            "isActive": true,
                            "metadata": null,
                            "products": [
                                {"store": "app_store", "productId": "com.app.monthly", "storeProductId": "com.app.monthly", "productType": "auto_renewable"}
                            ]
                        }
                    ]
                }
            ],
            "productEntitlements": {"com.app.monthly": ["premium"]},
            "preferredLocales": \(localesJSON)
        }
        """

        let offeringsCacheFile = cacheDir.appendingPathComponent("\(AppActorCacheResource.offerings.cacheKey).cache")

        func writeLegacyOfferingsFile() throws {
            let entry = AppActorCacheEntry(
                data: Data(legacyPayloadJSON.utf8),
                eTag: "W/\"legacy-keyless-etag\"",
                cachedAt: Date(),
                responseVerified: true,
                verificationResult: .verified
            )
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .secondsSince1970
            let encoded = try enc.encode(entry)
            let sealed = try XCTUnwrap(AppActorCacheCrypto.seal(encoded, cacheKey: AppActorCacheResource.offerings.cacheKey))
            try sealed.write(to: offeringsCacheFile, options: .atomic)
            XCTAssertTrue(FileManager.default.fileExists(atPath: offeringsCacheFile.path))
        }

        // 1. Direct cold-start disk load rejects and removes legacy cache
        try writeLegacyOfferingsFile()
        let manager1 = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
        let loaded = await manager1.loadFromDiskCache()
        XCTAssertNil(loaded, "Legacy pre-bump keyless cache must never be loaded")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: offeringsCacheFile.path),
            "Legacy pre-bump cache file must be cleared from disk on rejection"
        )

        // 2. cacheOnly rejects legacy cache with OFFERINGS_CACHE_MISS
        try writeLegacyOfferingsFile()
        let manager2 = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
        do {
            _ = try await manager2.getOfferings(fetchPolicy: .cacheOnly)
            XCTFail("Expected OFFERINGS_CACHE_MISS for legacy keyless cache")
        } catch let error as AppActorError {
            XCTAssertEqual(error.code, "OFFERINGS_CACHE_MISS")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: offeringsCacheFile.path))

        // 3. Offline launch with legacy cache does NOT serve old keyless offerings
        try writeLegacyOfferingsFile()
        client.getOfferingsHandler = { _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        let manager3 = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
        do {
            _ = try await manager3.getOfferings(fetchPolicy: .freshIfStale)
            XCTFail("Offline launch must not fall back to legacy keyless disk cache")
        } catch let error as AppActorError {
            XCTAssertTrue(error.isNetworkOrServerError)
        }
        let cachedAfterOffline = await manager3.cached
        XCTAssertNil(cachedAfterOffline)
        XCTAssertEqual(fetcher.fetchCalls.count, 0, "StoreKit enrichment must never run for rejected legacy cache")

        // 4. Offline bootstrap prefetch does NOT serve legacy cache
        try writeLegacyOfferingsFile()
        let manager4 = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
        await manager4.prefetchForBootstrap()
        let settled = await manager4.settledOfferings()
        XCTAssertNil(settled, "Offline bootstrap prefetch must not warm rejected legacy keyless cache")

        // 5. Online launch ignores legacy ETag (sends nil), fetches fresh 200, writes v2 cache
        try writeLegacyOfferingsFile()
        var receivedETags: [String?] = []
        let freshDTO = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [],
            productEntitlements: ["com.app.monthly": ["premium"]]
        )
        client.getOfferingsHandler = { eTag in
            receivedETags.append(eTag)
            return .fresh(freshDTO, eTag: "W/\"fresh-v2-etag\"", requestId: "req_upgrade", signatureVerified: true)
        }
        let manager5 = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
        _ = try await manager5.getOfferings(fetchPolicy: .freshIfStale)
        XCTAssertEqual(receivedETags, [nil], "Upgraded SDK must NOT send the legacy keyless cache's ETag")

        let upgradedEntry = await etagManager.cached(AppActorOfferingsManager.CachedPayload.self, for: .offerings)
        XCTAssertEqual(upgradedEntry?.value.schemaVersion, AppActorOfferingsManager.CachedPayload.currentSchemaVersion)
        XCTAssertEqual(upgradedEntry?.eTag, "W/\"fresh-v2-etag\"")
    }

    func testLegacyWrappedAndMismatchedSchemaVersionDiskCachesAreRejected() async throws {
        let localesJSON = try String(
            data: JSONEncoder().encode(Locale.preferredLanguages),
            encoding: .utf8
        )!
        let invalidPayloads: [(name: String, json: String)] = [
            (
                "legacy_wrapped_dto",
                #"{"dto":{"currentOffering":null,"offerings":[]},"preferredLocales":\#(localesJSON)}"#
            ),
            (
                "explicit_v1",
                #"{"schemaVersion":1,"currentOffering":null,"offerings":[],"preferredLocales":\#(localesJSON)}"#
            ),
            (
                "future_v999",
                #"{"schemaVersion":999,"currentOffering":null,"offerings":[],"preferredLocales":\#(localesJSON)}"#
            ),
        ]

        let offeringsCacheFile = cacheDir.appendingPathComponent("\(AppActorCacheResource.offerings.cacheKey).cache")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970

        for item in invalidPayloads {
            let entry = AppActorCacheEntry(
                data: Data(item.json.utf8),
                eTag: "W/\"etag-\(item.name)\"",
                cachedAt: Date(),
                responseVerified: true,
                verificationResult: .verified
            )
            let encoded = try enc.encode(entry)
            let sealed = try XCTUnwrap(AppActorCacheCrypto.seal(encoded, cacheKey: AppActorCacheResource.offerings.cacheKey))
            try sealed.write(to: offeringsCacheFile, options: .atomic)

            let manager = AppActorOfferingsManager(client: client, productFetcher: fetcher, etagManager: etagManager)
            let loaded = await manager.loadFromDiskCache()
            XCTAssertNil(loaded, "Expected \(item.name) to be rejected")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: offeringsCacheFile.path),
                "Expected \(item.name) file to be removed after rejection"
            )
        }
    }

    func testOfflineFallbackOfferingsNeverFallsBackToAnotherPackageOnMissingLookupKey() throws {
        let fallbackJSON = """
        {
            "data": {
                "currentOffering": {
                    "id": "off_fallback",
                    "lookupKey": "default",
                    "displayName": "Fallback",
                    "isCurrent": true,
                    "metadata": null,
                    "packages": []
                },
                "offerings": [
                    {
                        "id": "off_fallback",
                        "lookupKey": "default",
                        "displayName": "Fallback",
                        "isCurrent": true,
                        "metadata": null,
                        "packages": [
                            {
                                "id": "pkg_fallback_monthly",
                                "packageType": "monthly",
                                "displayName": "Monthly",
                                "position": 0,
                                "isActive": true,
                                "products": [
                                    {"store": "app_store", "productId": "com.app.monthly", "storeProductId": "com.app.monthly", "productType": "subscription"}
                                ]
                            },
                            {
                                "id": "pkg_fallback_annual",
                                "packageType": "annual",
                                "lookupKey": "pro_annual",
                                "displayName": "Annual",
                                "position": 1,
                                "isActive": true,
                                "products": [
                                    {"store": "app_store", "productId": "com.app.annual", "storeProductId": "com.app.annual", "productType": "subscription"}
                                ]
                            }
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        let fallback = try JSONDecoder().decode(FallbackOfferingsFile.self, from: fallbackJSON)
        let offerings = AppActorOfferingsManager.buildOfferings(
            from: fallback.dto,
            products: [
                "com.app.monthly": .init(displayPrice: "$9.99", price: 9.99, currencyCode: "USD", displayName: "Monthly", description: "Monthly"),
                "com.app.annual": .init(displayPrice: "$79.99", price: 79.99, currencyCode: "USD", displayName: "Annual", description: "Annual"),
            ]
        )

        let offering = try XCTUnwrap(offerings.current)
        XCTAssertEqual(offering.package(lookupKey: "pro_annual")?.id, "pkg_fallback_annual")
        XCTAssertNil(offering.package(lookupKey: "pro_monthly"), "Missing lookupKey must return nil and never fall back to annual or monthly")
        XCTAssertNil(offering.package(lookupKey: "monthly"), "Keyless package must not match by packageType")
    }
}
