import Foundation
import XCTest

@testable import Egasu

@MainActor
final class ClaudeResetAnnouncementTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeDefaults() -> UserDefaults {
        let suite = "ClaudeResetAnnouncementTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testIndependentOptInPersistsAndUpdatesPermissionState() {
        let defaults = makeDefaults()
        let settings = NotificationSettingsStore(defaults: defaults)
        XCTAssertFalse(settings.anyEnabled)
        var changes = 0
        settings.onClaudeResetAnnouncementsChange = { changes += 1 }
        settings.claudeResetAnnouncements = true
        settings.claudeResetAnnouncements = true
        XCTAssertTrue(settings.anyEnabled)
        let restored = NotificationSettingsStore(defaults: defaults)
        XCTAssertTrue(restored.isResetWatchOn(.claude))
        XCTAssertFalse(restored.claudeCreditExpiry)
        XCTAssertFalse(restored.isResetWatchOn(.codex))
        XCTAssertFalse(restored.isResetWatchOn(.antigravity))
        settings.claudeResetAnnouncements = false
        XCTAssertFalse(settings.anyEnabled)
        XCTAssertEqual(changes, 2)
    }

    private static let status = Data(
        #"""
        {"data":{"latest_reset":null,"latest_ambiguous":[
          {"id":"first","kind":"usage_reset","event_status":"confirmed","announced_at":null,"announced_on":"2026-11-29","first_published_at":"2026-12-01T01:00:00Z"},
          {"id":"second","kind":"usage_reset","event_status":"confirmed","announced_at":"2026-12-01T02:00:00Z","first_published_at":"2026-12-01T03:00:00Z"}],
          "announced_reset":{"id":"next","kind":"usage_reset","event_status":"announced","first_published_at":"2026-12-02T01:00:00Z","effective_at":"2026-12-05T06:00:00Z"},
          "active_watch":null,"reset_offers":[{"id":"offer"}]}}
        """#.utf8
    )

    func testAmbiguousDateAndScheduledResetHaveSeparateIdentities() throws {
        let events = try ClaudeResetAnnouncement.decode(Self.status)
        XCTAssertEqual(events.map(\.eventID), ["confirmed:first", "confirmed:second", "announced:next"])
        let backfill = try XCTUnwrap(events.first)
        XCTAssertEqual(backfill.announcedOn, "2026-11-29")
        let optIn = try XCTUnwrap(EgasuISO8601.date(from: "2026-11-30T12:00:00Z"))
        XCTAssertFalse(backfill.isNewConfirmation(since: optIn, now: start, wasPending: false))
        XCTAssertTrue(backfill.isNewConfirmation(since: optIn, now: start, wasPending: true))
        XCTAssertEqual(events[1].reportedAt, EgasuISO8601.date(from: "2026-12-01T02:00:00Z"))
        XCTAssertEqual(events.last?.effectiveAt, EgasuISO8601.date(from: "2026-12-05T06:00:00Z"))
    }

    func testRetractionsCancellationsAndOffersAreNotResets() throws {
        let body = Data(
            #"""
            {"data":{"latest_reset":{"id":"old","kind":"usage_reset","event_status":"retracted","first_published_at":"2026-12-01T00:00:00Z"},
            "latest_ambiguous":null,"announced_reset":{"id":"new","kind":"usage_reset","event_status":"cancelled","first_published_at":"2026-12-02T00:00:00Z"},
            "reset_offers":[{"id":"credit"}]}}
            """#.utf8
        )
        XCTAssertEqual(try ClaudeResetAnnouncement.decode(body), [])
        XCTAssertThrowsError(try ClaudeResetAnnouncement.decode(Data(#"{"data":{}}"#.utf8)))
        let malformed = String(decoding: Self.status, as: UTF8.self).replacingOccurrences(
            of: "2026-12-05T06:00:00Z",
            with: "invalid"
        )
        XCTAssertThrowsError(try ClaudeResetAnnouncement.decode(Data(malformed.utf8)))
    }

    func testAnonymousStatusRevalidationAndRateLimitNeverInventAWatch() async throws {
        let http = FakeHTTPClient(
            response: .init(statusCode: 200, headers: ["etag": "v1", "cache-control": "max-age=60"], body: Self.status)
        )
        let store = CodexResetWatchStore(feed: .claude, http: http)
        let first = await store.currentResult()
        XCTAssertEqual(first.announcements.count, 3)
        XCTAssertNil(first.watch)
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://clauderesets.com/api/v1/status")
        XCTAssertEqual(request.headers, ["Accept": "application/json", "User-Agent": "egasu"])
        XCTAssertNil(request.body)
        let cached = await store.currentResult()
        XCTAssertEqual(cached, first)
        XCTAssertEqual(http.requests.count, 1)
        http.response = .init(statusCode: 304, headers: [:], body: Data())
        let revalidated = await store.currentResult(force: true)
        XCTAssertEqual(http.requests.last?.headers["If-None-Match"], "v1")
        XCTAssertEqual(revalidated, first)
        http.response = .init(statusCode: 429, headers: ["retry-after": "60"], body: Data())
        let failed = await store.currentResult(force: true)
        XCTAssertTrue(failed.refreshFailed)
        XCTAssertTrue(failed.announcements.isEmpty)
        let delayed = await store.currentResult()
        XCTAssertEqual(delayed, failed)
        XCTAssertEqual(http.requests.count, 3)
    }

    func testActiveAnnouncementThenConfirmationAcrossRestartDoesNotReplayHistory() async {
        let defaults = makeDefaults()
        let earlier = start.addingTimeInterval(-100)
        let upcoming = ClaudeResetAnnouncement(id: "known", reportedAt: earlier, isConfirmed: false, effectiveAt: nil)
        let confirmed = ClaudeResetAnnouncement(id: "known", reportedAt: earlier, isConfirmed: true, effectiveAt: nil)
        let old = ClaudeResetAnnouncement(id: "past", reportedAt: earlier, isConfirmed: true, effectiveAt: nil)
        let next = ClaudeResetAnnouncement(
            id: "new",
            reportedAt: start.addingTimeInterval(1),
            isConfirmed: false,
            effectiveAt: nil
        )
        var messages: [String] = []
        func evaluator(_ date: Date) -> CodexResetWatchNotificationEvaluator {
            .init(
                feed: .claude,
                defaults: defaults,
                isEnabled: { true },
                now: { date },
                post: { _, _, subtitle, _, current in
                    XCTAssertTrue(current())
                    messages.append(subtitle)
                    return true
                }
            )
        }
        let initial = evaluator(start)
        await initial.receive(.init(announcements: [old, upcoming])).value
        await initial.receive(.init(announcements: [old, upcoming])).value
        let restored = evaluator(start.addingTimeInterval(30))
        await restored.receive(.init(announcements: [confirmed, next])).value
        await restored.receive(.init(announcements: [upcoming])).value
        await restored.receive(.init(announcements: [confirmed])).value
        XCTAssertEqual(
            messages,
            [L10n.metrics("Scheduled Reset"), L10n.metrics("Reset Announcement"), L10n.metrics("Scheduled Reset")]
        )
    }

    func testConfirmedEffectiveTimeAfterOptInSurvivesInitialFetchFailure() async {
        let defaults = makeDefaults()
        let settings = NotificationSettingsStore(defaults: defaults)
        var date = start
        let evaluator = CodexResetWatchNotificationEvaluator(
            feed: .claude,
            defaults: defaults,
            isEnabled: { settings.claudeResetAnnouncements },
            now: { date },
            post: { _, _, _, _, current in current() }
        )
        settings.claudeResetAnnouncements = true
        await evaluator.receive(.init(refreshFailed: true)).value
        func confirmed(_ id: String, _ offset: TimeInterval) -> ClaudeResetAnnouncement {
            .init(
                id: id,
                reportedAt: start.addingTimeInterval(-3600),
                isConfirmed: true,
                effectiveAt: start.addingTimeInterval(offset)
            )
        }
        date = start.addingTimeInterval(900)
        let result = CodexResetWatchResult(announcements: [
            confirmed("past", -1), confirmed("current", 60), confirmed("future", 901),
        ])
        await evaluator.receive(result).value
        await evaluator.receive(result).value
        XCTAssertEqual(defaults.stringArray(forKey: ResetWatchFeed.claude.deliveredKey), ["confirmed:current"])
    }

    func testFailedUpcomingDeliveryDoesNotReplayAnObsoleteAnnouncementAfterConfirmation() async {
        let defaults = makeDefaults()
        var attempts = 0
        let evaluator = CodexResetWatchNotificationEvaluator(
            feed: .claude,
            defaults: defaults,
            isEnabled: { true },
            now: { [start] in start },
            post: { _, _, _, _, _ in
                attempts += 1
                return attempts > 1
            }
        )
        for isConfirmed in [false, true, true, false] {
            let event = ClaudeResetAnnouncement(
                id: "same",
                reportedAt: start.addingTimeInterval(-60),
                isConfirmed: isConfirmed,
                effectiveAt: nil
            )
            await evaluator.receive(.init(announcements: [event])).value
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(defaults.stringArray(forKey: ResetWatchFeed.claude.deliveredKey), ["confirmed:same"])
    }

    func testExpiredFailedAndCancelledResultsDoNotConsumeANewEvent() async {
        let defaults = makeDefaults()
        let expired = ClaudeResetAnnouncement(id: "past", reportedAt: start, isConfirmed: false, effectiveAt: start)
        let event = ClaudeResetAnnouncement(id: "new", reportedAt: start, isConfirmed: true, effectiveAt: nil)
        var attempts = 0
        let evaluator = CodexResetWatchNotificationEvaluator(
            feed: .claude,
            defaults: defaults,
            isEnabled: { true },
            now: { [start] in start },
            post: { _, _, _, _, _ in
                attempts += 1
                return attempts > 1
            }
        )
        await evaluator.receive(.init(announcements: [expired])).value
        await evaluator.receive(.init(announcements: [event], refreshFailed: true)).value
        await evaluator.receive(.init(announcements: [event], refreshCancelled: true)).value
        XCTAssertEqual(attempts, 0)
        for _ in 0..<3 { await evaluator.receive(.init(announcements: [event])).value }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(defaults.stringArray(forKey: ResetWatchFeed.claude.deliveredKey), ["confirmed:new"])
    }

    func testDisablingDuringDeliveryInvalidatesNotificationAndClearsPendingAnnouncement() async {
        let settings = NotificationSettingsStore(defaults: makeDefaults())
        settings.claudeResetAnnouncements = true
        var attempts = 0
        let evaluator = CodexResetWatchNotificationEvaluator(
            feed: .claude,
            defaults: makeDefaults(),
            isEnabled: { settings.claudeResetAnnouncements },
            now: { [start] in start },
            post: { _, _, _, _, current in
                attempts += 1
                settings.claudeResetAnnouncements = false
                XCTAssertFalse(current())
                return false
            }
        )
        let earlier = start.addingTimeInterval(-100)
        await evaluator.receive(
            .init(announcements: [.init(id: "a", reportedAt: earlier, isConfirmed: false, effectiveAt: nil)])
        ).value
        evaluator.configurationDidChange()
        settings.claudeResetAnnouncements = true
        await evaluator.receive(
            .init(announcements: [.init(id: "a", reportedAt: earlier, isConfirmed: true, effectiveAt: nil)])
        ).value
        XCTAssertEqual(attempts, 1)
    }
}
