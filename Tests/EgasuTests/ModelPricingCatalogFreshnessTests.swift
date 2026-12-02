import XCTest

@testable import Egasu

final class ModelPricingCatalogFreshnessTests: XCTestCase {
    private var directory: URL!
    private static let originalFetch = Date(timeIntervalSince1970: 1_800_000_000)
    private static let bundleDate = originalFetch.addingTimeInterval(86_400)
    private static let revalidationDate = bundleDate.addingTimeInterval(86_400)
    private static let catalogSources: [ModelPricingStore.SourceID] = [.litellm, .modelsDev]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pricing-freshness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testNewerBundleOverridesOlderRuntimeCacheWhileOfflineAndPreservesUniqueModels() async throws {
        try await seedLegacyCache(at: Self.originalFetch)
        let (store, http) = try makeStore(at: Self.revalidationDate)

        let initial = await store.current()
        assertPrices(initial, shared: 2)
        await store.refreshNow()
        XCTAssertEqual(http.requests.count, 3)
        let afterFailure = await store.current()
        assertPrices(afterFailure, shared: 2)

        let (restarted, _) = try makeStore(at: Self.revalidationDate)
        let reloaded = await restarted.current()
        assertPrices(reloaded, shared: 2)
        await restarted.refreshNow()
    }

    func testNewerOrEquallyDatedRuntimeCacheRemainsPreferredWithinTTL() async throws {
        for fetchedAt in [Self.bundleDate, Self.bundleDate.addingTimeInterval(3600)] {
            try await seedLegacyCache(at: fetchedAt)
            let (store, http) = try makeStore(at: fetchedAt.addingTimeInterval(60))

            let pricing = await store.current()
            assertPrices(pricing, shared: 10)
            await store.refreshNow()
            XCTAssertTrue(http.requests.isEmpty)
        }
    }

    func test304PromotesRevalidatedCacheImmediatelyAndAfterRestart() async throws {
        for compactDate in [nil, Self.originalFetch] {
            try await seedLegacyCache(at: Self.originalFetch)
            try setCachedCatalogDate(compactDate)
            let (store, http) = try makeStore(at: Self.revalidationDate) { request in
                XCTAssertEqual(request.headers["If-None-Match"], "\"prices-v1\"")
                return HTTPResponse(statusCode: 304, headers: [:], body: Data())
            }

            let initial = await store.current()
            assertPrices(initial, shared: 2)
            await store.refreshNow()
            XCTAssertEqual(http.requests.count, 3)
            let revalidated = await store.current()
            assertPrices(revalidated, shared: 10)

            let (restarted, restartHTTP) = try makeStore(at: Self.revalidationDate)
            let reloaded = await restarted.current()
            assertPrices(reloaded, shared: 10)
            await restarted.refreshNow()
            XCTAssertTrue(restartHTTP.requests.isEmpty)
        }
    }

    func testUndatedCacheWithoutStateYieldsToDatedBundleAndKeepsUniqueModels() async throws {
        try await seedLegacyCache(at: Self.originalFetch)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("state.json"))
        let (store, _) = try makeStore(at: Self.revalidationDate)

        let pricing = await store.current()
        assertPrices(pricing, shared: 2)
        await store.refreshNow()
        let afterFailure = await store.current()
        assertPrices(afterFailure, shared: 2)
    }

    func testUndatedBundleAndCacheKeepCachePrecedence() async throws {
        try await seedLegacyCache(at: Self.originalFetch)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("state.json"))
        let (store, _) = try makeStore(at: Self.revalidationDate, bundleDate: nil)

        let pricing = await store.current()
        assertPrices(pricing, shared: 10)
        await store.refreshNow()
    }

    func testCompactDateDeterminesPrecedenceWithoutSourceState() async throws {
        for compactDate in [Self.originalFetch, Self.revalidationDate] {
            try await seedLegacyCache(at: Self.originalFetch)
            try setCachedCatalogDate(compactDate)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("state.json"))
            let (store, _) = try makeStore(at: Self.revalidationDate)

            let pricing = await store.current()
            assertPrices(pricing, shared: compactDate > Self.bundleDate ? 10 : 2)
            await store.refreshNow()
        }
    }

    func testDownloadedCatalogKeepsAcquisitionDateWithoutSourceState() async throws {
        let (downloaded, _) = try makeStore(at: Self.revalidationDate, handler: Self.respond)
        await downloaded.refreshNow()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("state.json"))
        let (restarted, _) = try makeStore(at: Self.revalidationDate)

        let pricing = await restarted.current()
        assertPrices(pricing, shared: 10)
        await restarted.refreshNow()
    }

    func testNewerCompactDateRemainsPreferredWithOlderSourceState() async throws {
        try await seedLegacyCache(at: Self.originalFetch)
        try setCachedCatalogDate(Self.revalidationDate)
        let (store, _) = try makeStore(at: Self.revalidationDate)

        let pricing = await store.current()
        assertPrices(pricing, shared: 10)
        await store.refreshNow()
    }

    private func seedLegacyCache(at date: Date) async throws {
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (store, _) = try makeStore(at: date, bundleDate: nil, handler: Self.respond)
        await store.refreshNow()
        // 이전 앱의 compact 본문에는 취득 시각이 없고 state.json에 성공 시각만 존재.
        try setCachedCatalogDate(nil)
    }

    private func setCachedCatalogDate(_ date: Date?) throws {
        for source in Self.catalogSources {
            let file = directory.appendingPathComponent("\(source.rawValue).json")
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            object["retrieved_at"] = date.map(EgasuISO8601.string)
            try JSONSerialization.data(withJSONObject: object).write(to: file, options: .atomic)
        }
    }

    private func assertPrices(
        _ pricing: ModelPricing,
        shared: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for source in Self.catalogSources {
            XCTAssertEqual(
                pricing.resolve(model: "\(source.rawValue)-shared")?.inputPerMillion,
                shared,
                file: file,
                line: line
            )
            XCTAssertEqual(
                pricing.resolve(model: "\(source.rawValue)-cache-only")?.inputPerMillion,
                11,
                file: file,
                line: line
            )
            XCTAssertEqual(
                pricing.resolve(model: "\(source.rawValue)-bundle-only")?.inputPerMillion,
                3,
                file: file,
                line: line
            )
        }
    }

    private func makeStore(
        at date: Date,
        bundleDate: Date? = ModelPricingCatalogFreshnessTests.bundleDate,
        handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse = { _ in
            throw URLError(.notConnectedToInternet)
        }
    ) throws -> (ModelPricingStore, RoutingHTTPClient) {
        var resources: [String: Data] = ["pricing_supplement": Self.supplement]
        for source in Self.catalogSources {
            var object: [String: Any] = [
                "models": [
                    "\(source.rawValue)-shared": ["i": 2, "o": 4, "cw": 2, "cr": 0.2],
                    "\(source.rawValue)-bundle-only": ["i": 3, "o": 6, "cw": 3, "cr": 0.3],
                ]
            ]
            object["retrieved_at"] = bundleDate.map(EgasuISO8601.string)
            resources["pricing_\(source.rawValue)_snapshot"] = try JSONSerialization.data(withJSONObject: object)
        }
        let bundled = resources
        let http = RoutingHTTPClient(handler: handler)
        return (
            ModelPricingStore(
                http: http,
                cacheDirectory: directory,
                now: { date },
                bundledData: { bundled[$0] }
            ),
            http
        )
    }

    private static let supplement = Data(#"{"pricing":{},"fast_multipliers":{},"alias_rules":[]}"#.utf8)

    private static func respond(to request: HTTPRequest) -> HTTPResponse {
        let body: Data
        if request.url.absoluteString.contains("litellm") {
            body = Data(
                #"{"litellm-shared":{"input_cost_per_token":0.00001,"output_cost_per_token":0.00002},"litellm-cache-only":{"input_cost_per_token":0.000011,"output_cost_per_token":0.000022}}"#
                    .utf8
            )
        } else if request.url.host() == "models.dev" {
            body = Data(
                #"{"provider":{"models":{"models_dev-shared":{"cost":{"input":10,"output":20}},"models_dev-cache-only":{"cost":{"input":11,"output":22}}}}}"#
                    .utf8
            )
        } else {
            body = supplement
        }
        return HTTPResponse(statusCode: 200, headers: ["etag": "\"prices-v1\""], body: body)
    }
}
