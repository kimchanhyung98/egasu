import XCTest

@testable import Egasu

/// 한도는 정상이고 로컬 이력 일부만 읽지 못한 조회의 계정 상태 — 갱신 실패와 구분.
@MainActor
final class AccountHistoryIncompleteStatusTests: XCTestCase {
    private let readWarning = "Some local usage files could not be read. Usage history may be incomplete."

    func testFreshQuotaWithOnlyHistoryReadWarningIsHistoryIncompleteAndRecovers() async {
        let runtime = HistoryWarningRuntime()
        let clean = runtime.snapshot
        runtime.snapshot.warning = readWarning
        runtime.snapshot.localHistoryOnlyWarning = readWarning
        let store = makeStore(runtime)

        await store.refresh(providerID: "codex", force: true)

        let partial = status(in: store)
        XCTAssertEqual(partial, .historyIncomplete(readWarning))
        XCTAssertEqual(partial.title, "History Incomplete")
        XCTAssertEqual(L10n.withLanguage(.korean) { partial.title }, "이력 일부 누락")
        XCTAssertEqual(L10n.withLanguage(.japanese) { partial.title }, "履歴の一部欠落")
        XCTAssertEqual(partial.message, readWarning)
        XCTAssertTrue(partial.canSwitch)

        // 캐시를 재사용하는 일반 새로 고침도 같은 상태 유지
        let cached = await store.refresh(providerID: "codex")
        XCTAssertEqual(cached, .cacheHit)
        XCTAssertEqual(status(in: store), .historyIncomplete(readWarning))

        runtime.snapshot = clean
        await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(status(in: store), .ready)
    }

    func testOtherWarningsOrReusedQuotaStillReportRefreshFailed() async {
        let combined = readWarning + " Shared Codex sign-in could not be verified."
        let cases: [(name: String, warning: String, historyOnly: String?, liveQuota: Bool)] = [
            ("다른 경고가 함께 있음", combined, readWarning, true),
            ("이번 조회에서 한도를 받지 못함", readWarning, readWarning, false),
            ("프로바이더가 이력 경고만이라고 표시하지 않음", readWarning, nil, true),
        ]
        for testCase in cases {
            let runtime = HistoryWarningRuntime()
            runtime.snapshot.warning = testCase.warning
            runtime.snapshot.localHistoryOnlyWarning = testCase.historyOnly
            if !testCase.liveQuota { runtime.snapshot.liveQuotaObservedAt = nil }
            let store = makeStore(runtime)

            await store.refresh(providerID: "codex", force: true)

            XCTAssertEqual(status(in: store), .refreshFailed(testCase.warning), testCase.name)
        }
    }

    func testCodexFreshQuotaWithUnreadableLogShowsHistoryIncomplete() async throws {
        let store = try codexStoreWithUnreadableLog(
            body:
                #"{"rate_limit":{"primary_window":{"used_percent":15,"limit_window_seconds":18000,"reset_after_seconds":60},"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":3600}},"credits":[]}"#
        )

        await store.refresh(providerID: "codex", force: true)

        let snapshot = try XCTUnwrap(store.localSnapshots["codex"])
        XCTAssertNil(snapshot.incompleteQuotaWindows)
        XCTAssertEqual(snapshot.warning, readWarning)
        XCTAssertEqual(status(in: store), .historyIncomplete(readWarning))
    }

    func testCodexResetCreditFailureAndUnreadableLogStillReportRefreshFailed() async throws {
        let store = try codexStoreWithUnreadableLog(
            body:
                #"{"rate_limit":{"primary_window":{"used_percent":15,"limit_window_seconds":18000,"reset_after_seconds":60},"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":3600}}}"#,
            resetStatus: 503
        )

        await store.refresh(providerID: "codex", force: true)

        let snapshot = try XCTUnwrap(store.localSnapshots["codex"])
        XCTAssertNil(snapshot.incompleteQuotaWindows)
        XCTAssertEqual(snapshot.isDegraded, true)
        XCTAssertEqual(status(in: store), .refreshFailed(readWarning))
    }

    func testMissingOrInvalidCodexQuotaWithUnreadableLogStillReportsRefreshFailed() async throws {
        for body in [
            "{}",
            #"{"rate_limit_reset_credits":{"available_count":2}}"#,
            #"{"rate_limit":{"primary_window":{"used_percent":15,"limit_window_seconds":18000,"reset_after_seconds":60},"secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":3600}},"additional_rate_limits":[{"limit_name":"GPT-5.3-Codex-Spark","rate_limit":"invalid"}]}"#,
            #"{"rate_limit":{"primary_window":{"limit_window_seconds":18000,"used_percent":"unknown"}}}"#,
            #"{"rate_limit":{"primary_window":{"limit_window_seconds":18000,"used_percent":"unknown"},"secondary_window":{"limit_window_seconds":604800,"used_percent":5}}}"#,
        ] {
            let store = try codexStoreWithUnreadableLog(body: body)
            await store.refresh(providerID: "codex", force: true)
            XCTAssertEqual(status(in: store), .refreshFailed(readWarning), body)
        }
    }

    private func codexStoreWithUnreadableLog(body: String, resetStatus: Int = 200) throws -> WidgetDataStore {
        let now = try XCTUnwrap(EgasuISO8601.date(from: "2026-11-06T01:01:00Z"))
        let home = try CodexLogFixture.makeHome()
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data("invalid compressed log".utf8).write(to: sessions.appendingPathComponent("unreadable.jsonl.zst"))
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.resetCreditsURL {
                return .init(statusCode: resetStatus, headers: [:], body: Data(#"{"available_count":0}"#.utf8))
            }
            return .init(statusCode: 200, headers: [:], body: Data(body.utf8))
        }
        let provider = CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": home.path]),
                files: FakeFiles([
                    home.appendingPathComponent("auth.json").path: #"{"tokens":{"access_token":"token"}}"#
                ]),
                keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: http),
            logUsageScanner: CodexLogFixture.scanner(home: home),
            includeSharedUsage: false,
            now: { now },
            pricing: { .empty }
        )
        let suiteName = "EgasuTests.AccountHistoryIncomplete.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return WidgetDataStore(
            registry: WidgetRegistry.from([provider]),
            providers: [provider],
            cache: ProviderSnapshotCache(userDefaults: defaults),
            defaults: defaults
        )
    }

    func testClaudeFreshQuotaWithUnreadableHistoryMarksOnlyTheHistoryWarning() async throws {
        let now = try XCTUnwrap(EgasuISO8601.date(from: "2026-02-20T16:00:00.000Z"))
        let home = try ClaudeLogFixture.makeHome(files: [
            "project-a/session.jsonl": ClaudeLogFixture.usageLine(
                timestamp: "2026-02-20T16:00:00.000Z",
                input: 100,
                output: 50,
                costUSD: 0.25
            )
        ])
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent("projects/project-a/session.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: log.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path) }
        XCTAssertFalse(FileManager.default.isReadableFile(atPath: log.path))
        let http = FakeHTTPClient(response: .init(statusCode: 200, headers: [:], body: Data()))
        let provider = ClaudeProvider(
            authStore: ClaudeAuthStore(
                environment: FakeEnvironment(["CLAUDE_CONFIG_DIR": "/tmp/claude"]),
                files: FakeFiles([
                    "/tmp/claude/.claude.json": claudeUsageTestIdentity(),
                    "/tmp/claude/.credentials.json":
                        #"{"claudeAiOauth":{"accessToken":"token","subscriptionType":"pro","scopes":["user:profile"]}}"#,
                ]),
                keychain: FakeKeychain(),
                now: { now }
            ),
            usageClient: ClaudeUsageClient(httpClient: http),
            usageStateStore: isolatedClaudeUsageStore(),
            logUsageScanner: ClaudeLogFixture.scanner(home: home),
            includeSharedUsage: false,
            now: { now },
            pricing: { .empty }
        )

        for body in ["{}", #"{"extra_usage":{"is_enabled":true,"used_credits":30,"monthly_limit":100}}"#] {
            http.response = .init(statusCode: 200, headers: [:], body: Data(body.utf8))
            let missing = await provider.refresh()
            XCTAssertEqual(missing.warning, readWarning)
            XCTAssertFalse(missing.hasOnlyLocalHistoryWarning, body)
        }

        let quota =
            #"{"five_hour":{"utilization":25,"resets_at":"2099-01-01T00:00:00.000Z"},"seven_day":{"utilization":60,"resets_at":"2099-01-02T00:00:00.000Z"}}"#
        http.response = .init(statusCode: 200, headers: [:], body: Data(quota.utf8))
        let failedRead = await provider.refresh()

        XCTAssertEqual(failedRead.warning, readWarning)
        XCTAssertNotNil(failedRead.liveQuotaObservedAt)
        XCTAssertTrue(failedRead.hasOnlyLocalHistoryWarning)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
        let recovered = await provider.refresh()

        XCTAssertNil(recovered.warning)
        XCTAssertFalse(recovered.hasOnlyLocalHistoryWarning)
    }

    private func status(in store: WidgetDataStore) -> AccountStatus {
        store.accountStatus(for: "codex", localState: .ready(identityKey: "account", label: nil))
    }

    private func makeStore(_ runtime: HistoryWarningRuntime) -> WidgetDataStore {
        let suiteName = "EgasuTests.AccountHistoryIncomplete.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return WidgetDataStore(
            registry: WidgetRegistry.from([runtime]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults),
            defaults: defaults
        )
    }
}

@MainActor
private final class HistoryWarningRuntime: ProviderRuntime {
    let provider = CodexProvider.makeProvider(id: "codex")
    let widgetDescriptors: [WidgetDescriptor] = []
    var snapshot = ProviderSnapshot(
        providerID: "codex",
        displayName: "Codex",
        lines: [.progress(label: "Weekly", used: 42, limit: 100, format: .percent)],
        liveQuotaObservedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )

    func refresh() async -> ProviderSnapshot { snapshot }
}
