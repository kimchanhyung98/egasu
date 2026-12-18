import XCTest
import os

@testable import Egasu

/// GitHub 요청 제한 응답의 재시도 시각 해석과 갱신 일정 전달.
final class CopilotRateLimitRetryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRetryDatePrefersRetryAfterThenRateLimitResetWhenNoRequestsRemain() throws {
        let httpDate = "Fri, 15 Jan 2027 08:00:00 GMT"
        let cases: [([String: String], Date?)] = [
            (
                ["retry-after": "120", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "1800000900"],
                now.addingTimeInterval(120)
            ),
            (["retry-after": httpDate], try XCTUnwrap(HTTPDateFormatter.date(from: httpDate))),
            (
                ["retry-after": "soon", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "1800000900"],
                Date(timeIntervalSince1970: 1_800_000_900)
            ),
            (["x-ratelimit-remaining": "12", "x-ratelimit-reset": "1800000900"], nil),
            (["x-ratelimit-remaining": "0", "x-ratelimit-reset": "later"], nil),
            ([:], nil),
        ]
        for (headers, expected) in cases {
            let response = HTTPResponse(statusCode: 403, headers: headers, body: Data())
            XCTAssertEqual(CopilotUsageError.rateLimitRetryDate(response, now: now), expected, "\(headers)")
        }
    }

    @MainActor
    func testRateLimitedQuotaCarriesGitHubRetryTimeToTheRefreshSchedule() async {
        let now = now
        let provider = CopilotProvider(
            authStore: CopilotAuthStore(
                files: FakeFiles([
                    CopilotAuthStore.editorAppsPath: #"{ "github.com": { "oauth_token": "gho_editor" } }"#
                ]),
                keychain: FakeKeychain()
            ),
            usageClient: CopilotUsageClient(
                http: FakeHTTPClient(
                    response: HTTPResponse(statusCode: 429, headers: ["retry-after": "90"], body: Data())
                )
            ),
            usageScanner: .init(databasePath: { nil }),
            sharedUsage: .init(collectors: []),
            now: { now }
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorCategory, .rateLimited)
        XCTAssertEqual(snapshot.failureRetryAt, now.addingTimeInterval(90))
        XCTAssertNotNil(snapshot.failureRetryIdentity)
        XCTAssertNil(snapshot.usageRetryAfter)
        XCTAssertEqual(
            L10n.withLanguage(.korean) { snapshot.errorPresentation?.localized },
            "GitHub의 요청 제한으로 Copilot 사용량을 확인할 수 없습니다. 잠시 후 다시 시도하세요."
        )
    }

    @MainActor
    func testFailedManualRefreshPreservesTheOriginalServerDeadline() async throws {
        let fixture = try makeFixture()
        let deadline = now.addingTimeInterval(1_800)
        await fixture.store.refreshAll(cadence: .regular)
        XCTAssertEqual(fixture.store.scheduledRefreshDate(for: "copilot"), deadline)

        fixture.clock = now.addingTimeInterval(20)
        fixture.http.response = .init(statusCode: 503, headers: [:], body: Data())
        await fixture.store.refreshAll(force: true, trigger: .manual)
        XCTAssertEqual(fixture.http.requests.count, 2)
        XCTAssertEqual(fixture.store.scheduledRefreshDate(for: "copilot"), deadline)
        fixture.clock = now.addingTimeInterval(301)
        await fixture.store.refreshAll(cadence: .regular)
        XCTAssertEqual(fixture.http.requests.count, 2)
        fixture.clock = deadline
        await fixture.store.refreshAll(cadence: .regular)
        XCTAssertEqual(fixture.http.requests.count, 3)
    }

    @MainActor
    func testRegularRefreshDetectsChangedEditorLoginDuringServerWait() async throws {
        let fixture = try makeFixture()
        await fixture.store.refreshAll(cadence: .regular)
        try fixture.files.writeText(CopilotAuthStore.editorAppsPath, #"{"github.com":{"oauth_token":"gho_second"}}"#)
        fixture.http.response = .init(statusCode: 503, headers: [:], body: Data())
        fixture.clock = now.addingTimeInterval(301)
        await fixture.store.refreshAll(cadence: .regular)

        XCTAssertEqual(fixture.http.requests.count, 2)
        XCTAssertEqual(fixture.http.requests.last?.headers["Authorization"], "token gho_second")
        XCTAssertEqual(
            fixture.store.scheduledRefreshDate(for: "copilot"),
            fixture.clock.addingTimeInterval(RefreshSetting.interval)
        )
    }

    @MainActor
    func testManualFailureWithAnotherTokenDoesNotInheritThePreviousWait() async throws {
        let fixture = try makeFixture()
        await fixture.store.refreshAll(cadence: .regular)
        fixture.clock = now.addingTimeInterval(20)
        try fixture.files.writeText(CopilotAuthStore.editorAppsPath, #"{"github.com":{"oauth_token":"gho_second"}}"#)
        fixture.http.response = .init(statusCode: 503, headers: [:], body: Data())
        await fixture.store.refreshAll(force: true, trigger: .manual)
        XCTAssertEqual(fixture.http.requests.count, 2)
        XCTAssertEqual(
            fixture.store.scheduledRefreshDate(for: "copilot"),
            fixture.clock.addingTimeInterval(RefreshSetting.interval)
        )
    }

    @MainActor
    func testTimedOutManualRefreshUsesTheLoginThatSentTheRequest() async throws {
        for changed in [false, true] {
            let count = OSAllocatedUnfairLock(initialState: 0)
            let client = RoutingHTTPClient { _ in
                if count.withLock({
                    $0 += 1
                    return $0
                }) == 1 {
                    return .init(statusCode: 429, headers: ["retry-after": "1800"], body: Data())
                }
                try await Task.sleep(for: .seconds(10))
                throw URLError(.timedOut)
            }
            let fixture = try makeFixture(http: client, timeout: 1)
            await fixture.store.refreshAll(cadence: .regular)
            let deadline = now.addingTimeInterval(1_800)
            XCTAssertEqual(fixture.store.scheduledRefreshDate(for: "copilot"), deadline)
            fixture.clock = now.addingTimeInterval(20)
            if changed {
                try fixture.files.writeText(
                    CopilotAuthStore.editorAppsPath,
                    #"{"github.com":{"oauth_token":"gho_new"}}"#
                )
            }
            await fixture.store.refreshAll(force: true, trigger: .manual)
            XCTAssertEqual(client.requests.count, 2)
            XCTAssertEqual(
                fixture.store.scheduledRefreshDate(for: "copilot"),
                changed ? fixture.clock.addingTimeInterval(RefreshSetting.interval) : deadline
            )
        }
    }

    @MainActor
    func testUnreadableCredentialFileCannotConfirmAChangeToTheKeychainLogin() async throws {
        for path in [CopilotAuthStore.editorAppsPath, CopilotAuthStore.editorHostsPath, CopilotAuthStore.ghHostsPath] {
            let fixture = try makeFixture()
            await fixture.store.refreshAll(cadence: .regular)
            fixture.clock = now.addingTimeInterval(301)
            try fixture.files.remove(CopilotAuthStore.editorAppsPath)
            try fixture.files.writeText(path, "unreadable")
            fixture.files.unreadablePaths.insert(path)
            fixture.keychain.value = "gho_other"
            let outcome = await fixture.store.refresh(providerID: "copilot")
            XCTAssertEqual(outcome, .backedOff, path)
            XCTAssertEqual(fixture.http.requests.count, 1, path)
        }
    }

    @MainActor
    func testUnconfirmedLoginKeepsWaitAndChangedKeychainLoginAllowsRefresh() async throws {
        let fixture = try makeFixture()
        try fixture.files.remove(CopilotAuthStore.editorAppsPath)
        fixture.keychain.value = "gho_first"
        await fixture.store.refreshAll(cadence: .regular)
        fixture.clock = now.addingTimeInterval(301)
        fixture.keychain.value = nil
        let blocked = await fixture.store.refresh(providerID: "copilot")
        XCTAssertEqual(blocked, .backedOff)
        XCTAssertEqual(fixture.http.requests.count, 1)

        fixture.keychain.value = "gho_second"
        fixture.http.response = .init(statusCode: 429, headers: ["retry-after": "600"], body: Data())
        await fixture.store.refresh(providerID: "copilot")
        XCTAssertEqual(fixture.http.requests.count, 2)
        XCTAssertEqual(fixture.store.scheduledRefreshDate(for: "copilot"), fixture.clock.addingTimeInterval(600))
    }

    @MainActor private final class Fixture {
        let files = FakeFiles([CopilotAuthStore.editorAppsPath: #"{"github.com":{"oauth_token":"gho_first"}}"#])
        let keychain = FakeKeychain()
        let http = FakeHTTPClient(response: .init(statusCode: 429, headers: ["retry-after": "1800"], body: Data()))
        let time: OSAllocatedUnfairLock<Date>
        var clock: Date {
            get { time.withLock { $0 } }
            set { time.withLock { $0 = newValue } }
        }
        var store: WidgetDataStore!

        init(clock: Date) { time = OSAllocatedUnfairLock(initialState: clock) }
    }

    @MainActor
    private func makeFixture(
        http: HTTPClient? = nil,
        timeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout
    ) throws -> Fixture {
        let suite = "EgasuTests.CopilotRetry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(clock: now)
        let time = fixture.time
        let provider = CopilotProvider(
            authStore: .init(files: fixture.files, keychain: fixture.keychain),
            usageClient: .init(http: http ?? fixture.http),
            usageScanner: .init(databasePath: { nil }),
            sharedUsage: .init(collectors: []),
            defaults: defaults,
            now: { time.withLock { $0 } }
        )
        fixture.store = WidgetDataStore(
            registry: WidgetRegistry.from([provider]),
            providers: [provider],
            cache: ProviderSnapshotCache(userDefaults: defaults, now: { time.withLock { $0 } }),
            defaults: defaults,
            now: { time.withLock { $0 } },
            providerRefreshTimeout: timeout
        )
        return fixture
    }
}
