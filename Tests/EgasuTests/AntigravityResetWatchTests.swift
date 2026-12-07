import Foundation
import XCTest

@testable import Egasu

final class AntigravityResetWatchTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static var deadline: Date { now.addingTimeInterval(3_600) }

    // MARK: - Decoder

    func testWatchLevelsUseFixedChancesWithoutCommunityVotes() throws {
        for (level, chance) in [("elevated", 50.0), ("strong", 80.0)] {
            let watch = try XCTUnwrap(
                AntigravityResetWatchDecoder.decode(Self.activeBody(level: level), at: Self.now),
                level
            )
            XCTAssertEqual(watch.chancePercent, chance, level)
            XCTAssertEqual(watch.deadline, Self.deadline, level)
            XCTAssertFalse(watch.isScheduled, level)
            XCTAssertNil(watch.communityYesPercent, level)
            XCTAssertEqual(watch.eventID, "watch-observed:\(EgasuISO8601.string(from: Self.now))", level)
        }
    }

    func testReportedChanceTakesPrecedenceOverLevel() throws {
        for (json, chance) in [("35", 35.0), ("35.5", 35.5)] {
            let watch = try XCTUnwrap(
                AntigravityResetWatchDecoder.decode(Self.activeBody(level: "strong", chanceJSON: json), at: Self.now)
            )
            XCTAssertEqual(watch.chancePercent, chance, json)
        }
    }

    func testInvalidLevelChanceOrDeadlineFailsInsteadOfShowingNoForecast() {
        let bodies = [
            Self.activeBody(level: "extreme"),
            Self.activeBody(level: "strong", chanceJSON: "101"),
            Self.activeBody(level: "strong", deadlineJSON: #""not-a-date""#),
            Data(#"{"data":{"scheduled_reset":null}}"#.utf8),
        ]
        for body in bodies {
            XCTAssertThrowsError(try AntigravityResetWatchDecoder.decode(body, at: Self.now))
        }
    }

    func testScheduledResetWithoutTimeUsesFixedChanceAndNeverExpires() throws {
        let body = Data(
            #"""
            {"data":{"scheduled_reset":{"id":"2129","status":"scheduled","announced_at":"2026-12-05T22:05:13Z",
            "text":"Resetting soon","source":{"type":"x_post","author":"a","url":"https://x.com/a/status/2129"}},
            "active_watch":null}}
            """#.utf8
        )
        let watch = try XCTUnwrap(AntigravityResetWatchDecoder.decode(body, at: Self.now))
        XCTAssertEqual(watch.chancePercent, 99)
        XCTAssertNil(watch.deadline)
        XCTAssertTrue(watch.isScheduled)
        XCTAssertEqual(watch.eventID, "scheduled:2129")
        XCTAssertFalse(watch.isExpired(at: .distantFuture))
    }

    func testExpiredOrMissingWatchMeansNoForecast() throws {
        XCTAssertNil(
            try AntigravityResetWatchDecoder.decode(
                Self.activeBody(level: "strong", deadline: Self.now),
                at: Self.now
            )
        )
        // 실제 응답 형식 — 완료된 리셋만 있고 예정·활성 watch는 없음.
        let quiet = Data(
            #"""
            {"data":{"latest_reset":{"id":"1","announced_at":"2026-12-05T22:05:13Z","kind":"unspecified",
            "models":["gemini"],"plans":["all"],"trigger":"none","limit_change":null,"note":null,"text":"Reset",
            "source":{"type":"x_post","author":"a","url":"https://x.com/a/status/1"},"sources":[]},
            "scheduled_reset":null,"active_watch":null,
            "stats":{"total":19,"last_reset_at":"2026-12-05T22:05:13Z","days_since_last":1.1,
            "avg_interval_days":11,"median_interval_days":6,"longest_gap_days":44}},
            "meta":{"api_version":"v1","generated_at":"2026-12-07T01:27:52Z"}}
            """#.utf8
        )
        XCTAssertNil(try AntigravityResetWatchDecoder.decode(quiet, at: Self.now))
    }

    // MARK: - Store

    func testStoreReadsAntigravityFeedWithoutVoteRequests() async throws {
        let http = AntigravityWatchHTTPClient([
            HTTPResponse(statusCode: 200, headers: ["cache-control": "public, max-age=60"], body: Self.activeBody())
        ])
        let store = CodexResetWatchStore(feed: .antigravity, http: http, now: { Self.now })

        let result = await store.currentResult()

        XCTAssertEqual(result.watch?.chancePercent, 80)
        XCTAssertNil(result.watch?.communityYesPercent)
        XCTAssertFalse(result.refreshFailed)
        let urls = await http.requestedURLs()
        XCTAssertEqual(urls, ["https://agyresets.com/api/v1/status"], "투표 집계 요청 없음")
    }

    func testStoreReportsAbsentWhenFeedHasNoActiveWatch() async {
        let http = AntigravityWatchHTTPClient([
            HTTPResponse(
                statusCode: 200,
                headers: [:],
                body: Data(#"{"data":{"scheduled_reset":null,"active_watch":null}}"#.utf8)
            )
        ])
        let store = CodexResetWatchStore(feed: .antigravity, http: http, now: { Self.now })

        let result = await store.currentResult()

        XCTAssertNil(result.watch)
        XCTAssertTrue(result.isAbsent)
    }

    // MARK: - Presentation

    @MainActor
    func testResolvedWatchHidesVoteShareAndLeavesCodexUntouched() throws {
        let descriptors = AntigravityProvider().widgetDescriptors
        let descriptor = try XCTUnwrap(descriptors.first { $0.id == "antigravity.resetWatch" })
        let ids = descriptors.map(\.id)
        XCTAssertEqual(
            ids.firstIndex(of: "antigravity.resetWatch"),
            ids.firstIndex(of: "antigravity.argonWeekly").map { $0 + 1 },
            "Argon Weekly 뒤에 배치"
        )
        let watch = CodexResetWatch(chancePercent: 80, deadline: Self.deadline)

        let data = WidgetDataResolver.resolve(
            descriptor,
            snapshot: nil,
            codexResetWatch: .init(),
            antigravityResetWatch: .init(watch: watch)
        )

        XCTAssertEqual(data.used, 80)
        XCTAssertEqual(data.forecast?.hasCommunityVotes, false)
        XCTAssertNil(data.communityVoteLabel)
        XCTAssertNil(data.communityVoteTick)

        let codexDescriptor = try XCTUnwrap(
            CodexProvider().widgetDescriptors.first { $0.id == "codex.resetWatch" }
        )
        let codex = WidgetDataResolver.resolve(
            codexDescriptor,
            snapshot: nil,
            codexResetWatch: .init(),
            antigravityResetWatch: .init(watch: watch)
        )
        XCTAssertFalse(codex.hasData, "다른 출처의 예측을 섞지 않음")
        XCTAssertEqual(codex.forecast?.hasCommunityVotes, true)
    }

    // MARK: - Fixtures

    private static func activeBody(
        level: String = "strong",
        chanceJSON: String = "null",
        deadline: Date = deadline
    ) -> Data {
        activeBody(level: level, chanceJSON: chanceJSON, deadlineJSON: "\"\(EgasuISO8601.string(from: deadline))\"")
    }

    private static func activeBody(
        level: String = "strong",
        chanceJSON: String = "null",
        deadlineJSON: String
    )
        -> Data
    {
        Data(
            """
            {"data":{"scheduled_reset":null,"active_watch":{"level":"\(level)","reason":"load",
            "reset_chance_percent":\(chanceJSON),"observed_at":"\(EgasuISO8601.string(from: now))",
            "expires_at":\(deadlineJSON),"rule":"r","track_record":"t","text":"x",
            "source":{"type":"x_post","author":"a","url":"https://x.com/a/status/9"}}}}
            """.utf8
        )
    }
}

@MainActor
final class AntigravityResetWatchNotificationTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "AntigravityResetWatchNotificationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testSettingIsIndependentFromCodexAndDefaultsOff() {
        let defaults = makeDefaults()
        let settings = NotificationSettingsStore(defaults: defaults)
        var antigravityChanges = 0
        var codexChanges = 0
        settings.onAntigravityResetWatchChange = { antigravityChanges += 1 }
        settings.onCodexResetWatchChange = { codexChanges += 1 }

        XCTAssertFalse(settings.antigravityResetWatch)
        XCTAssertFalse(settings.anyEnabled)

        settings.antigravityResetWatch = true

        XCTAssertEqual(antigravityChanges, 1)
        XCTAssertEqual(codexChanges, 0)
        XCTAssertTrue(settings.anyEnabled)
        XCTAssertTrue(settings.isResetWatchOn(.antigravity))
        XCTAssertFalse(settings.isResetWatchOn(.codex))
        XCTAssertTrue(NotificationSettingsStore(defaults: defaults).antigravityResetWatch)
    }

    func testDeliveryUsesAntigravityIdentityAndSeparateHistory() async {
        let defaults = makeDefaults()
        var posts: [(id: String, title: String, body: String)] = []
        let evaluator = CodexResetWatchNotificationEvaluator(
            feed: .antigravity,
            defaults: defaults,
            isEnabled: { true },
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            post: { id, title, _, body, isCurrent in
                guard isCurrent() else { return false }
                posts.append((id, title, body))
                return true
            }
        )
        let watch = CodexResetWatch(
            chancePercent: 80,
            deadline: Date(timeIntervalSince1970: 1_800_003_600),
            eventID: "watch-observed:1"
        )

        await evaluator.receive(.init(watch: watch)).value
        await evaluator.receive(.init(watch: watch)).value

        XCTAssertEqual(posts.count, 1, "같은 이벤트는 한 번만 통지")
        XCTAssertEqual(posts.first?.id, "antigravity.resetWatch")
        XCTAssertEqual(posts.first?.title, "Antigravity Reset Watch")
        XCTAssertEqual(posts.first?.body, "A new public forecast for an Antigravity reset is available.")
        XCTAssertEqual(
            defaults.stringArray(forKey: "openusage.notifications.antigravityResetWatch.delivered.v1"),
            ["watch-observed:1"]
        )
        XCTAssertNil(defaults.stringArray(forKey: "openusage.notifications.codexResetWatch.delivered.v1"))
    }

    func testRefreshGateFollowsTheAntigravityMetric() {
        let name = "EgasuTests.AntigravityResetWatchGate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let layout = LayoutStore(
            registry: WidgetRegistry.from(ProviderCatalog.make()),
            defaults: defaults,
            storageKey: "layout"
        )
        let metricID = ResetWatchFeed.antigravity.metricID
        layout.setMetricEnabled("codex.resetWatch", false)

        layout.setMetricEnabled(metricID, true)
        XCTAssertTrue(AppContainer.needsResetWatch(layout: layout, notificationsEnabled: false, metricID: metricID))
        XCTAssertFalse(AppContainer.needsResetWatch(layout: layout, notificationsEnabled: false))

        layout.setMetricEnabled(metricID, false)
        XCTAssertFalse(AppContainer.needsResetWatch(layout: layout, notificationsEnabled: false, metricID: metricID))
        XCTAssertTrue(AppContainer.needsResetWatch(layout: layout, notificationsEnabled: true, metricID: metricID))
    }
}

private actor AntigravityWatchHTTPClient: HTTPClient {
    private var responses: [HTTPResponse]
    private var urls: [String] = []

    init(_ responses: [HTTPResponse]) { self.responses = responses }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        urls.append(request.url.absoluteString)
        guard !responses.isEmpty else { throw URLError(.badServerResponse) }
        return responses.removeFirst()
    }

    func requestedURLs() -> [String] { urls }
}
