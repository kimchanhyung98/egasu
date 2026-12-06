import Foundation

/// 번들·디스크 캐시·원격 피드의 모델 가격표 관리.
/// `current()`는 보유한 가격표를 즉시 반환하고 갱신 기한이 지난 출처를 백그라운드에서 재검증.
actor ModelPricingStore {
    static let shared = ModelPricingStore(workQueue: .shared)

    /// 마지막 성공 후 재검증까지의 간격.
    private static let refreshInterval: TimeInterval = 60 * 60
    /// 실패한 출처의 재시도 간격 — 사용량 조회마다 같은 실패 로그 반복 방지.
    private static let failureRetryInterval: TimeInterval = 30 * 60

    enum SourceID: String, CaseIterable, Codable, Sendable {
        case litellm
        case modelsDev = "models_dev"
        case supplement
    }

    private struct SourceState: Codable {
        var sourceURL: URL?
        var etag: String?
        var fetchedAt: Date?
        var failedAt: Date?
    }

    /// 출처와 본문을 한 파일에 원자적으로 저장 — 갱신 상태 저장 전 중단되어도 다른 피드의 캐시 수용 금지.
    private struct CachedSupplement: Codable {
        var sourceURL: URL
        var body: Data
    }

    private let http: any HTTPClient
    private let cacheDirectory: URL
    private let now: @Sendable () -> Date
    private let sourceURLs: [SourceID: URL]
    private let bundledData: @Sendable (String) -> Data?
    private let workQueue: BackgroundWorkQueue

    private var loaded = false
    private var pricing: ModelPricing = .empty
    private var sourceStates: [SourceID: SourceState] = [:]
    private var refreshTask: Task<Void, Never>?

    init(
        http: any HTTPClient = URLSessionHTTPClient(),
        cacheDirectory: URL? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        sourceURLs: [SourceID: URL] = ModelPricingStore.defaultSourceURLs,
        bundledData: @escaping @Sendable (String) -> Data? = ModelPricingStore.bundledResourceData,
        workQueue: BackgroundWorkQueue = BackgroundWorkQueue()
    ) {
        self.http = http
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory
        self.now = now
        self.sourceURLs = sourceURLs
        self.bundledData = bundledData
        self.workQueue = workQueue
    }

    static let defaultSourceURLs: [SourceID: URL] = [
        .litellm: URL(
            string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
        )!,
        .modelsDev: URL(string: "https://models.dev/api.json")!,
        .supplement: URL(string: "https://egasu.chanhyung.kim/pricing_supplement.json")!,
    ]

    private static var defaultCacheDirectory: URL {
        StorageNamespace.current.applicationSupportDirectory()
            .appendingPathComponent("pricing", isDirectory: true)
    }

    private static func bundledResourceData(_ resourceName: String) -> Data? {
        guard let url = Bundle.egasuResources.url(forResource: resourceName, withExtension: "json") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    /// 한 번의 수집·파싱에 사용할 불변 가격표 반환 — 진행 중인 갱신 결과는 다음 호출에 반영.
    func current() -> ModelPricing {
        loadIfNeeded()
        if refreshTask == nil, SourceID.allCases.contains(where: isDue) {
            refreshTask = Task { await self.refreshDueSources() }
        }
        return pricing
    }

    /// 갱신 기한이 지난 출처의 재검증 완료까지 대기 — 이미 진행 중인 갱신이 있으면 함께 대기.
    func refreshNow() async {
        loadIfNeeded()
        if refreshTask == nil {
            refreshTask = Task { await self.refreshDueSources() }
        }
        await refreshTask?.value
    }

    // MARK: - Initial load (bundled + disk cache)

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        sourceStates = readSourceStates()
        if sourceStates[.supplement]?.sourceURL != sourceURLs[.supplement] {
            sourceStates[.supplement] = SourceState(sourceURL: sourceURLs[.supplement])
        }
        rebuildPricing()
    }

    private func rebuildPricing() {
        pricing = ModelPricing(
            supplement: loadSupplement(),
            primary: loadCatalog(.litellm),
            secondary: loadCatalog(.modelsDev)
        )
    }

    private func loadSupplement() -> PricingSupplement {
        let cached = decodedCachedSupplement()
        let bundled = decodedBundledSupplement()
        if cached == nil {
            sourceStates[.supplement]?.etag = nil
            sourceStates[.supplement]?.fetchedAt = nil
        }
        switch (cached, bundled) {
        case (let cached?, let bundled?):
            let cachedDate = Self.supplementDate(cached.updatedAt)
            let bundledDate = Self.supplementDate(bundled.updatedAt)
            if let bundledDate, cachedDate.map({ bundledDate > $0 }) ?? true {
                return bundled
            }
            return cached
        case (let cached?, nil): return cached
        case (nil, let bundled?): return bundled
        case (nil, nil): return PricingSupplement()
        }
    }

    /// 날짜 전용 값은 UTC 자정으로 해석. 누락·비정상 날짜는 가장 오래된 값, 동률은 캐시 우선.
    private static func supplementDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let timestamp = value.count == 10 ? "\(value)T00:00:00Z" : value
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: timestamp), formatter.string(from: date) == timestamp else {
            AppLog.warn("pricing", "Supplement updated_at is not a valid UTC date or timestamp; treating it as undated")
            return nil
        }
        return date
    }

    private func decodedCachedSupplement() -> PricingSupplement? {
        guard let data = readCache(.supplement) else { return nil }
        do {
            let cached = try JSONDecoder().decode(CachedSupplement.self, from: data)
            guard cached.sourceURL == sourceURLs[.supplement] else { return nil }
            return try PricingSupplement.decode(from: cached.body)
        } catch {
            AppLog.warn("pricing", "Cached supplement has no readable source and pricing data; using bundled pricing")
            return nil
        }
    }

    private func decodedBundledSupplement() -> PricingSupplement? {
        guard let bundled = bundledData("pricing_supplement") else {
            AppLog.error("pricing", "bundled pricing_supplement.json missing")
            return nil
        }
        do {
            return try PricingSupplement.decode(from: bundled)
        } catch {
            AppLog.error("pricing", "bundled pricing_supplement.json unreadable: \(error.localizedDescription)")
            return nil
        }
    }

    /// 같은 모델은 취득·재검증 시각이 최신인 가격표 우선. 한쪽에만 있는 모델은 유지.
    private func loadCatalog(_ source: SourceID) -> PricingCatalog {
        var catalog = PricingCatalog()
        let resourceName = source == .litellm ? "pricing_litellm_snapshot" : "pricing_models_dev_snapshot"
        if let bundled = bundledData(resourceName) {
            do {
                catalog = try PricingCatalogCodecs.catalogFromCompact(bundled)
            } catch {
                AppLog.error("pricing", "bundled \(resourceName).json unreadable: \(error.localizedDescription)")
            }
        } else {
            AppLog.error("pricing", "bundled \(resourceName).json missing")
        }
        if let cached = decodedCachedCatalog(source) {
            let cachedDate = [
                cached.retrievedAt.flatMap(EgasuISO8601.date), sourceStates[source]?.fetchedAt,
            ].compactMap { $0 }.max()
            if let bundledDate = catalog.retrievedAt.flatMap(EgasuISO8601.date),
                cachedDate.map({ bundledDate > $0 }) ?? true
            {
                return cached.merging(catalog)
            }
            return catalog.merging(cached)
        }
        sourceStates[source]?.etag = nil
        sourceStates[source]?.fetchedAt = nil
        // 디스크 캐시가 손상되어도 이미 읽은 정상 가격표는 유지하고 다음 요청에서 본문 재조회.
        let previous = source == .litellm ? pricing.primary : pricing.secondary
        return previous.entries.isEmpty ? catalog : previous
    }

    private func decodedCachedCatalog(_ source: SourceID) -> PricingCatalog? {
        guard let data = readCache(source) else { return nil }
        do {
            let cached = try PricingCatalogCodecs.catalogFromCompact(data)
            guard !cached.entries.isEmpty else { throw PricingCodecError.noUsableEntries }
            return cached
        } catch {
            AppLog.warn("pricing", "cached \(source.rawValue) catalog unreadable: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Refresh

    private func isDue(_ source: SourceID) -> Bool {
        let state = sourceStates[source] ?? SourceState()
        if let failedAt = state.failedAt, now().timeIntervalSince(failedAt) < Self.failureRetryInterval {
            return false
        }
        guard let fetchedAt = state.fetchedAt else { return true }
        return now().timeIntervalSince(fetchedAt) >= Self.refreshInterval
    }

    private func refreshDueSources() async {
        defer { refreshTask = nil }
        await workQueue.run("pricing") { await self.refreshSources() }
    }

    private func refreshSources() async {
        var changed = false
        for source in SourceID.allCases where isDue(source) {
            if await fetch(source) {
                changed = true
            }
        }
        if changed {
            rebuildPricing()
            AppLog.info(
                "pricing",
                "pricing refreshed (\(pricing.primary.entries.count) LiteLLM, \(pricing.secondary.entries.count) models.dev, \(pricing.supplement.pricing.count) supplement models)"
            )
        }
        writeSourceStates()
    }

    /// 출처 하나를 재검증하고 캐시 갱신 — 가격표 재구성이 필요하면 true 반환.
    private func fetch(_ source: SourceID) async -> Bool {
        guard let url = sourceURLs[source] else { return false }
        let operation: DiagnosticOperation =
            switch source {
            case .litellm: .pricingLiteLLM
            case .modelsDev: .pricingModelsDev
            case .supplement: .pricingSupplement
            }
        var state = sourceStates[source] ?? SourceState()
        var request = HTTPRequest(method: "GET", url: url, timeout: 30)
        if let etag = state.etag {
            request.headers["If-None-Match"] = etag
        }
        do {
            let response = try await http.send(request)
            switch response.statusCode {
            case 200:
                let validated = try validatedCacheData(source, body: response.body)
                let cacheData =
                    source == .supplement
                    ? try JSONEncoder().encode(CachedSupplement(sourceURL: url, body: validated))
                    : validated
                try writeCache(source, data: cacheData)
                state.etag = response.header("etag")
                state.fetchedAt = now()
                state.failedAt = nil
                sourceStates[source] = state
                AppDiagnostics.record(operation, result: .success)
                return true
            case 304:
                let hasCache =
                    source == .supplement ? decodedCachedSupplement() != nil : decodedCachedCatalog(source) != nil
                // 304에는 가격표가 없으므로 요청 이후에도 읽을 수 있는 캐시 본문이 필요.
                guard request.headers["If-None-Match"] != nil, hasCache else {
                    state.etag = nil
                    state.fetchedAt = nil
                    throw PricingFetchError.unusableNotModified
                }
                state.fetchedAt = now()
                state.failedAt = nil
                sourceStates[source] = state
                AppDiagnostics.record(operation, result: .success)
                return source != .supplement
            default:
                throw PricingFetchError.httpStatus(response.statusCode)
            }
        } catch {
            state.failedAt = now()
            sourceStates[source] = state
            AppDiagnostics.failure(
                operation,
                error: error,
                localContext: "Pricing refresh failed; keeping cached data"
            )
            return false
        }
    }

    /// 응답을 검증한 뒤 저장할 본문 반환 — 공개 가격표는 축약하고 보충표는 원본 유지.
    /// 해석 실패 시 오류를 던져 기존 정상 캐시 보존.
    private func validatedCacheData(_ source: SourceID, body: Data) throws -> Data {
        switch source {
        case .litellm:
            var catalog = try PricingCatalogCodecs.catalogFromLiteLLM(body)
            catalog.retrievedAt = EgasuISO8601.string(from: now())
            return try PricingCatalogCodecs.compactData(from: catalog)
        case .modelsDev:
            var catalog = try PricingCatalogCodecs.catalogFromModelsDev(body)
            catalog.retrievedAt = EgasuISO8601.string(from: now())
            return try PricingCatalogCodecs.compactData(from: catalog)
        case .supplement:
            _ = try PricingSupplement.decode(from: body)
            return body
        }
    }

    // MARK: - Disk cache

    private func cacheFile(_ source: SourceID) -> URL {
        cacheDirectory.appendingPathComponent("\(source.rawValue).json")
    }

    private var stateFile: URL {
        cacheDirectory.appendingPathComponent("state.json")
    }

    private func readCache(_ source: SourceID) -> Data? {
        try? Data(contentsOf: cacheFile(source))
    }

    private func writeCache(_ source: SourceID, data: Data) throws {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: cacheFile(source), options: .atomic)
    }

    private func readSourceStates() -> [SourceID: SourceState] {
        guard let data = try? Data(contentsOf: stateFile),
            let states = try? JSONDecoder().decode([SourceID: SourceState].self, from: data)
        else {
            return [:]
        }
        return states
    }

    private func writeSourceStates() {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(sourceStates)
            try data.write(to: stateFile, options: .atomic)
            AppDiagnostics.record(.pricingCache, result: .success)
        } catch {
            AppDiagnostics.failure(.pricingCache, error: error)
        }
    }
}

private enum PricingFetchError: Error, LocalizedError, CategorizedError {
    var errorCategory: ErrorCategory {
        switch self {
        case .httpStatus(let code): .http(code)
        case .unusableNotModified: .decoding
        }
    }

    case httpStatus(Int)
    case unusableNotModified

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code): return "HTTP \(code)"
        case .unusableNotModified: return "Pricing response did not include a usable price table"
        }
    }
}
