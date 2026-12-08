import XCTest
import CryptoKit
@testable import AppActor

private final class Block1HTTPStubProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var responder: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { Self.responder }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class Block1SecurityAndMoneySafetyTests: XCTestCase {

    override func tearDown() {
        AppActorClock.reset()
        Block1HTTPStubProtocol.lock.withLock { Block1HTTPStubProtocol.responder = nil }
        super.tearDown()
    }

    // MARK: - 1. Dynamic Entitlement Expiration & Clock Calibration

    func testDynamicEntitlementExpirationEvaluatedAgainstCalibratedClock() {
        let now = Date()
        let active = AppActorEntitlementInfo(
            id: "pro",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(3600)
        )
        let expired = AppActorEntitlementInfo(
            id: "pro_expired",
            isActive: true,
            productID: "com.app.monthly",
            expirationDate: now.addingTimeInterval(-60)
        )
        let lifetime = AppActorEntitlementInfo(
            id: "lifetime",
            isActive: true,
            productID: "com.app.lifetime",
            expirationDate: nil
        )
        let disabled = AppActorEntitlementInfo(
            id: "disabled",
            isActive: false,
            productID: "com.app.lifetime",
            expirationDate: nil
        )

        let snapshot = AppActorCustomerInfo(entitlements: [
            "pro": active,
            "pro_expired": expired,
            "lifetime": lifetime,
            "disabled": disabled
        ])

        XCTAssertTrue(snapshot.hasActiveEntitlement("pro"))
        XCTAssertFalse(snapshot.hasActiveEntitlement("pro_expired"))
        XCTAssertTrue(snapshot.hasActiveEntitlement("lifetime"))
        XCTAssertFalse(snapshot.hasActiveEntitlement("disabled"))
        XCTAssertEqual(snapshot.activeEntitlementKeys, ["pro", "lifetime"])

        // Simulate calibrated clock jumping 2 hours forward past `active`'s expirationDate
        AppActorClock.calibrate(serverTimestamp: now.addingTimeInterval(7200).timeIntervalSince1970)
        XCTAssertFalse(snapshot.hasActiveEntitlement("pro"))
        XCTAssertTrue(snapshot.hasActiveEntitlement("lifetime"))
        XCTAssertEqual(snapshot.activeEntitlementKeys, ["lifetime"])
    }

    func testOfflineCacheGraceDropsStaleSnapshotAfter3DaysAndFallsThroughToStoreKit() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("block1-grace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let diskStore = AppActorCacheDiskStore(directory: cacheDir)
        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)
        let client = MockPaymentClient()
        let skChecker = MockStoreKitEntitlementChecker()
        skChecker.productIds = ["com.app.annual"]

        let offeringsDTO = AppActorOfferingsResponseDTO(
            currentOffering: nil,
            offerings: [],
            productEntitlements: ["com.app.annual": ["pro"]]
        )
        await etagManager.storeFresh(offeringsDTO, for: .offerings, eTag: "off_1", verified: true)

        let manager = AppActorCustomerManager(
            client: client,
            etagManager: etagManager,
            entitlementChecker: skChecker,
            cacheTTL: 24 * 60 * 60,
            offlineCacheGraceTTL: 0.05
        )
        let cachedPremium = AppActorCustomerInfo(
            entitlements: [
                "pro": AppActorEntitlementInfo(
                    id: "pro",
                    isActive: true,
                    productID: "com.app.monthly",
                    expirationDate: Date().addingTimeInterval(86400)
                )
            ],
            appUserId: "user_grace",
            verification: .verified
        )
        await manager.seedCache(info: cachedPremium, eTag: "etag_grace", appUserId: "user_grace", verified: true)
        let freshCached = await manager.cachedInfo(appUserId: "user_grace")
        XCTAssertNotNil(freshCached)

        // Wait past bounded offline grace window
        try await Task.sleep(nanoseconds: 100_000_000)

        let staleCached = await manager.cachedInfo(appUserId: "user_grace")
        XCTAssertNil(staleCached, "Snapshot past offline grace must NOT continue masquerading as .verified")

        client.getCustomerHandler = { _, _ in
            throw AppActorError.networkError(URLError(.notConnectedToInternet))
        }
        do {
            _ = try await manager.getCustomerInfo(appUserId: "user_grace")
            XCTFail("Expected transient error instead of serving expired offline cache")
        } catch let err as AppActorError {
            XCTAssertTrue(err.isTransient)
        }

        let offlineKeys = await manager.activeEntitlementKeysOffline(appUserId: "user_grace")
        XCTAssertEqual(offlineKeys, ["pro"], "Should fall through to StoreKit 2 after offline grace expires")
    }

    // MARK: - 2. Unsigned 4xx, 408, Consumables & Decoding Money Protection

    func testUnsigned4xxAnd408RemainRetryableAndNeverFinishTransactions() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Block1HTTPStubProtocol.self]
        let httpClient = AppActorPaymentClient(
            baseURL: URL(string: "https://api.test.invalid")!,
            apiKey: "pk_test_123",
            session: URLSession(configuration: config),
            maxRetries: 1,
            verifySignatures: true,
            requireSignatures: true
        )

        for statusCode in [403, 408] {
            Block1HTTPStubProtocol.lock.withLock {
                Block1HTTPStubProtocol.responder = { request in
                    let resp = HTTPURLResponse(
                        url: request.url!,
                        statusCode: statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/html"]
                    )!
                    return (resp, Data("<html>WAF/Timeout</html>".utf8))
                }
            }

            let store = InMemoryPaymentQueueStore()
            let processor = AppActorPaymentProcessor(store: store, client: httpClient)
            let req = AppActorReceiptPostRequest(
                appUserId: "user_1",
                appId: "com.test",
                environment: "sandbox",
                bundleId: "com.test",
                storefront: "USA",
                sourceIntent: "purchase",
                signedTransactionInfo: "jws_1",
                signedAppTransactionInfo: nil,
                transactionId: "tx_\(statusCode)",
                productId: "com.test.consumable",
                idempotencyKey: "apple:tx_\(statusCode)",
                originalTransactionId: "tx_\(statusCode)",
                offeringId: nil,
                packageId: nil
            )

            do {
                _ = try await httpClient.postReceipt(req)
                XCTFail("Expected error for HTTP \(statusCode)")
            } catch let error as AppActorError {
                XCTAssertFalse(error.isSignatureVerified)
                XCTAssertFalse(error.isPermanentClientError, "HTTP \(statusCode) unsigned must NOT be permanent")
                XCTAssertTrue(error.isTransient, "HTTP \(statusCode) unsigned must be transient")
            }

            let item = AppActorPaymentQueueItem(
                key: "apple:tx_\(statusCode)",
                bundleId: "com.test",
                environment: "sandbox",
                transactionId: "tx_\(statusCode)",
                jws: "jws_1",
                signedAppTransactionInfo: nil,
                appUserId: "user_1",
                productId: "com.test.consumable",
                isConsumable: true,
                originalTransactionId: "tx_\(statusCode)",
                storefront: "USA",
                offeringId: nil,
                packageId: nil,
                phase: .needsPost,
                attemptCount: 0,
                nextRetryAt: Date(),
                firstSeenAt: Date(),
                lastSeenAt: Date(),
                lastError: nil,
                sources: [.purchase],
                claimedAt: nil
            )
            store.upsert(item)
            await processor.kick()
            try await Task.sleep(nanoseconds: 200_000_000)

            let persisted = store.allItems().first
            XCTAssertEqual(persisted?.phase, .needsPost, "HTTP \(statusCode) must stay retryable in queue")
            XCTAssertFalse(store.isPosted(key: item.ledgerKey))
        }
    }

    func testConsumableOkResponseRequiresExplicitFinishTrueAndCustomerBeforeMarkingPosted() async throws {
        let store = InMemoryPaymentQueueStore()
        let mockClient = MockPaymentClient()
        let processor = AppActorPaymentProcessor(store: store, client: mockClient)

        let item = AppActorPaymentQueueItem(
            key: "apple:tx_cons",
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: "tx_cons",
            jws: "jws_cons",
            signedAppTransactionInfo: nil,
            appUserId: "user_cons",
            productId: "com.test.coins_100",
            isConsumable: true,
            originalTransactionId: "tx_cons",
            storefront: "USA",
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: Date(),
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )

        // Missing customer + nil finishTransaction must NOT mark ledger or drop item
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: nil,
                requestId: "req_unconfirmed",
                finishTransaction: nil,
                signatureVerified: true
            )
        }
        store.upsert(item)
        await processor.drainAll()

        XCTAssertEqual(store.allItems().first?.phase, .needsPost)
        XCTAssertFalse(store.isPosted(key: item.ledgerKey))

        // Explicit finishTransaction == true + non-nil customer confirms fulfillment
        mockClient.postReceiptHandler = { _ in
            AppActorReceiptPostResponse(
                status: "ok",
                customer: AppActorCustomerDTO(entitlements: [:]),
                requestId: "req_confirmed",
                finishTransaction: true,
                signatureVerified: true
            )
        }
        var retryReady = try XCTUnwrap(store.allItems().first)
        retryReady.nextRetryAt = Date().addingTimeInterval(-1)
        store.update(retryReady)
        await processor.drainAll()

        XCTAssertTrue(store.allItems().isEmpty)
        XCTAssertTrue(store.isPosted(key: item.ledgerKey))
    }

    // MARK: - 3. Cross-User StoreKit Isolation & Posted Ledger Scoping

    func testStoreKitEligibilityRejectsCrossUserUpgradedAndExpiredTransactions() {
        let now = Date()
        let tokenA = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_a")
        let tokenB = AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_b")

        XCTAssertNotEqual(tokenA, tokenB)
        XCTAssertEqual(
            tokenA,
            AppActorUserDefaultsPaymentStorage.deterministicAppAccountToken(for: "user_a"),
            "appAccountToken must be deterministic per user"
        )

        XCTAssertTrue(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ))

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenB,
            now: now
        ), "User A transaction must NOT leak to User B")

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: true,
            expirationDate: now.addingTimeInterval(3600),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ), "Upgraded transactions must be ignored")

        XCTAssertFalse(AppActorStoreKitEntitlementChecker.isTransactionEligible(
            revocationDate: nil,
            isUpgraded: false,
            expirationDate: now.addingTimeInterval(-1),
            transactionAppAccountToken: tokenA,
            expectedAppAccountToken: tokenA,
            now: now
        ), "Expired transactions must be ignored")
    }

    func testPostedLedgerIsolatedBetweenUsers() async {
        let store = InMemoryPaymentQueueStore()
        let client = MockPaymentClient()
        let processor = AppActorPaymentProcessor(store: store, client: client)
        client.postReceiptHandler = { _ in AppActorReceiptPostResponse(status: "ok", requestId: "r1") }

        let itemA = AppActorPaymentQueueItem(
            key: "apple:tx_shared",
            bundleId: "com.test",
            environment: "sandbox",
            transactionId: "tx_shared",
            jws: "jws",
            signedAppTransactionInfo: nil,
            appUserId: "user_a",
            productId: "pro",
            originalTransactionId: "tx_shared",
            storefront: nil,
            offeringId: nil,
            packageId: nil,
            phase: .needsPost,
            attemptCount: 0,
            nextRetryAt: Date(),
            firstSeenAt: Date(),
            lastSeenAt: Date(),
            lastError: nil,
            sources: [.purchase],
            claimedAt: nil
        )
        store.upsert(itemA)
        await processor.drainAll()
        XCTAssertTrue(store.isPosted(key: itemA.ledgerKey))

        var itemB = itemA
        itemB.appUserId = "user_b"
        let alreadyForB = await processor.isAlreadyPosted(itemB)
        XCTAssertFalse(alreadyForB, "Ledger entry for user_a must not swallow user_b post/restore")
    }

    // MARK: - 4. Disk Cache AES-GCM Integrity & Tamper Rejection

    func testDiskCacheRejectsPlaintextTamperedAndCrossResourceSwappedFiles() async throws {
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("block1-crypto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let diskStore = AppActorCacheDiskStore(directory: cacheDir)
        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)

        let infoA = AppActorCustomerInfo(
            entitlements: ["pro": AppActorEntitlementInfo(id: "pro", isActive: true)],
            appUserId: "user_a",
            verification: .verified
        )
        await etagManager.storeFresh(infoA, for: .customer(appUserId: "user_a"), eTag: "e_a", verified: true)

        let urlA = cacheDir.appendingPathComponent("\(AppActorCacheResource.customer(appUserId: "user_a").cacheKey).cache")
        let urlB = cacheDir.appendingPathComponent("\(AppActorCacheResource.customer(appUserId: "user_b").cacheKey).cache")

        let sealedBytes = try Data(contentsOf: urlA)
        XCTAssertFalse(
            String(decoding: sealedBytes, as: UTF8.self).contains("user_a"),
            "Cache payload must be encrypted rather than plaintext JSON"
        )

        // Swapping user_a's cache file into user_b's path must fail AAD tag verification and delete
        try sealedBytes.write(to: urlB, options: .atomic)
        let swappedLoad = await diskStore.load(.customer(appUserId: "user_b"))
        XCTAssertNil(swappedLoad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlB.path))

        // Writing forged plaintext JSON to a .cache file must fail and be deleted
        let forgedPlaintext = Data(#"{"data":"","cachedAt":0,"responseVerified":true,"verificationResult":"verified"}"#.utf8)
        try forgedPlaintext.write(to: urlB, options: .atomic)
        let forgedLoad = await diskStore.load(.customer(appUserId: "user_b"))
        XCTAssertNil(forgedLoad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlB.path))
    }

    // MARK: - 5. Clock Calibration on Verified Nonce Response

    func testClockCalibrationSucceedsOnVerifiedNonceResponseDespiteClockSkew() throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let v1Pub = signingKey.publicKey
        let serverNow = Date(timeIntervalSince1970: 1_796_700_000) // Dec 2026
        let skewedDeviceNow = serverNow.addingTimeInterval(-7200)   // Device clock 2h behind (> 300s)
        let body = Data(#"{"status":"ok"}"#.utf8)
        let nonce = "nonce-clock-1"
        let timestampStr = String(Int(serverNow.timeIntervalSince1970))
        let binding = ResponseSignatureVerifier.requestBinding(method: "GET", target: "/v1/customers/u1", body: nil)
        let payload = "\(nonce)\n\(timestampStr)\n200\npk_test\n\(binding)\n\(String(decoding: body, as: UTF8.self))"
        let sig = Data(try signingKey.signature(for: Data(payload.utf8))).base64EncodedString()

        let http = HTTPURLResponse(
            url: URL(string: "https://api.appactor.test/v1/customers/u1")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "X-AppActor-Request-Nonce": nonce,
                "X-AppActor-Signature": sig,
                "X-AppActor-Signature-Timestamp": timestampStr
            ]
        )!

        // Pure verify fails due to 2h clock skew
        let rawResult = ResponseSignatureVerifier.verify(
            response: http,
            body: body,
            sentNonce: nonce,
            apiKey: "pk_test",
            requestPath: "/v1/customers/u1",
            method: "GET",
            requestBody: nil,
            v1Key: v1Pub,
            rootKey: nil,
            now: skewedDeviceNow.timeIntervalSince1970
        )
        XCTAssertEqual(rawResult, .timestampOutOfRange)

        // verifyWithClockCalibration succeeds cryptographically and calibrates AppActorClock
        let calibratedResult = ResponseSignatureVerifier.verifyWithClockCalibration(
            response: http,
            body: body,
            sentNonce: nonce,
            apiKey: "pk_test",
            requestPath: "/v1/customers/u1",
            method: "GET",
            requestBody: nil,
            v1Key: v1Pub,
            rootKey: nil,
            deviceNow: { skewedDeviceNow.timeIntervalSince1970 }
        )
        XCTAssertEqual(calibratedResult, .success)
        XCTAssertTrue(AppActorClock.hasCalibrated())
        XCTAssertEqual(
            AppActorClock.calibratedTimestamp(deviceNow: skewedDeviceNow.timeIntervalSince1970),
            serverNow.timeIntervalSince1970,
            accuracy: 2.0
        )
    }

    func testBackwardClockRollbackPastFiveMinutesInvalidatesFreshnessAndOfflineGrace() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppActorBackwardDriftTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let diskStore = AppActorCacheDiskStore(directory: dir)
        let resource = AppActorCacheResource.customer(appUserId: "user_clock_rollback")
        let customer = AppActorCustomerInfo(appUserId: "user_clock_rollback")
        let data = try JSONEncoder().encode(customer)
        let futureVerifiedDate = Date().addingTimeInterval(20 * 60) // 20 min in the future (> 5 min maxClockBackwardDrift)
        let futureEntry = AppActorCacheEntry(
            data: data,
            eTag: "etag_future",
            cachedAt: futureVerifiedDate,
            verifiedAt: futureVerifiedDate,
            responseVerified: true,
            verificationResult: .verified
        )
        await diskStore.save(futureEntry, for: resource)

        let etagManager = AppActorETagManager(diskStore: diskStore, responseVerificationEnabled: true)
        let isFresh = await etagManager.isFresh(for: resource, ttl: 24 * 60 * 60)
        let withinGrace = await etagManager.isWithinOfflineGrace(for: resource, ttl: 3 * 24 * 60 * 60)

        XCTAssertFalse(isFresh, "Cache timestamps >5m ahead of current calibrated clock must not stay fresh")
        XCTAssertFalse(withinGrace, "Cache timestamps >5m ahead of current calibrated clock must not extend offline grace")
    }
}
