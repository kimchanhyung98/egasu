import XCTest

@testable import Egasu

/// 계정 상세의 다음 자동 사용 대상 미리보기 — 읽기 전용이며 다른 계정의 권을 섞지 않음.
@MainActor
final class CodexAutoResetPreviewTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testPreviewShowsTheEarliestUnusedResetOfThisAccountOnly() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        let bob = try login("bob")
        fixture.auto.receive(
            snapshot(card: "codex", login: alice, credits: [credit(at: 900), credit(at: 1_800)])
        )
        fixture.auto.receive(snapshot(card: "codex@other", login: bob, credits: [credit(at: 300)]))

        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .scheduled(expiry: now.addingTimeInterval(900)))
        XCTAssertEqual(fixture.auto.nextUse(for: bob.key), .scheduled(expiry: now.addingTimeInterval(300)))
    }

    func testSameUserInAnotherWorkspaceKeepsSeparateResets() throws {
        let fixture = try makeFixture()
        let first = try login("alice", workspace: "workspace-a")
        let second = try login("alice", workspace: "workspace-b")
        XCTAssertNotEqual(first.key, second.key)
        fixture.auto.receive(
            snapshot(card: "codex", login: first, workspace: "workspace-a", credits: [credit(at: 900)])
        )
        fixture.auto.receive(
            snapshot(card: "codex@b", login: second, workspace: "workspace-b", credits: [credit(at: 300)])
        )

        XCTAssertEqual(fixture.auto.nextUse(for: first.key), .scheduled(expiry: now.addingTimeInterval(900)))
        XCTAssertEqual(fixture.auto.nextUse(for: second.key), .scheduled(expiry: now.addingTimeInterval(300)))
    }

    func testResetsExpiringInTheSameSecondCountOnceAfterAnAttempt() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        fixture.auto.receive(
            snapshot(card: "codex", login: alice, credits: [credit(at: 200), credit(at: 200.5)])
        )

        fixture.auto.willSubmit(alice.binding, expiry: now.addingTimeInterval(200))

        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .alreadyTried)

        fixture.auto.receive(
            snapshot(card: "codex", login: alice, credits: [credit(at: 200), credit(at: 200.5), credit(at: 900)])
        )
        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .scheduled(expiry: now.addingTimeInterval(900)))
    }

    func testNothingToUseWithoutFutureResetsOrEnabledCards() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        fixture.auto.receive(snapshot(card: "codex", login: alice, credits: [credit(at: -60)]))
        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .none)
        XCTAssertEqual(
            L10n.withLanguage(.korean) { CodexAutoReset.NextUse.none.summary(now: now) },
            "사용할 만료 예정 초기화권이 없습니다."
        )
        XCTAssertEqual(
            L10n.withLanguage(.japanese) { CodexAutoReset.NextUse.alreadyTried.summary(now: now) },
            "期限が近い次のリセットはすでに使用を試みました。"
        )
        let scheduled = CodexAutoReset.NextUse.scheduled(expiry: now.addingTimeInterval(900))
        XCTAssertTrue(L10n.withLanguage(.korean) { scheduled.summary(now: now) }.hasPrefix("만료 5분 전인 "))

        fixture.auto.receive(snapshot(card: "codex", login: alice, credits: [credit(at: 900)]))
        fixture.cardEnabled = false
        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .none)
    }

    func testPreviewDistinguishesMissingDetailsFromConfirmedZeroAndKeepsVerifiedTargets() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        for (body, expected) in [
            ("{}", CodexAutoReset.NextUse.unverified),
            (#"{"rate_limit_reset_credits":{"available_count":2}}"#, .unverified),
            (#"{"rate_limit_reset_credits":{"available_count":0}}"#, .none),
        ] {
            let mapped = try CodexUsageMapper.mapUsageResponse(
                .init(statusCode: 200, headers: [:], body: Data(body.utf8)),
                now: now
            )
            var value = snapshot(card: "codex", login: alice, credits: mapped.resetCredits)
            value.lines = mapped.lines
            fixture.auto.receive(value)
            XCTAssertEqual(fixture.auto.nextUse(for: alice.key), expected, body)
        }
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"available_count":2,"credits":[{"id":"a","status":"available"}]}"#.utf8)
        )
        let mapped = try CodexUsageMapper.mapUsageResponse(response, resetCredits: response, now: now)
        var partial = snapshot(card: "codex", login: alice, credits: mapped.resetCredits)
        partial.lines = mapped.lines
        fixture.auto.receive(partial)
        let next = fixture.auto.nextUse(for: alice.key)
        XCTAssertEqual(next, .unverified)
        XCTAssertEqual(
            L10n.withLanguage(.korean) { next.summary(now: now) },
            "자동으로 사용할 수 있는 초기화권을 확인할 수 없습니다."
        )
        fixture.auto.receive(snapshot(card: "codex@copy", login: alice, credits: [credit(at: 900)]))
        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .scheduled(expiry: now.addingTimeInterval(900)))
    }

    func testSharingRequiresTheSameUserAndWorkspaceAndStopsWhenTheOtherCardIsRemoved() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        let other = try login("alice", workspace: "other")
        fixture.auto.receive(snapshot(card: "codex", login: alice, credits: []))
        fixture.auto.receive(snapshot(card: "codex@other", login: other, workspace: "other", credits: []))
        fixture.auto.receive(snapshot(card: "codex@bob", login: try login("bob"), credits: []))
        XCTAssertFalse(fixture.auto.sharesSetting(for: alice.key))
        fixture.auto.receive(snapshot(card: "codex@copy", login: alice, credits: []))
        XCTAssertTrue(fixture.auto.sharesSetting(for: alice.key))
        fixture.auto.invalidate(["codex@copy"])
        XCTAssertFalse(fixture.auto.sharesSetting(for: alice.key))
    }

    func testInvalidIdentityAndWorkspaceExplainWhyAutomaticUseIsUnavailable() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        var value = snapshot(card: "codex", login: alice, credits: [credit(at: 600)])
        XCTAssertEqual(CodexAutoReset.verificationIssue(for: nil), .refresh)
        XCTAssertNil(CodexAutoReset.verificationIssue(for: value))
        fixture.auto.receive(value)
        value.codexSwitchIdentity = "other"
        XCTAssertEqual(CodexAutoReset.verificationIssue(for: value), .workspace)
        fixture.auto.receive(value)
        XCTAssertEqual(fixture.auto.nextUse(for: alice.key), .none)
        value.liveQuotaAccountKey = try login("bob").key
        XCTAssertEqual(CodexAutoReset.verificationIssue(for: value), .identity)
        value.liveQuotaObservedAt = nil
        XCTAssertEqual(CodexAutoReset.verificationIssue(for: value), .refresh)
    }

    func testPreviewSeparatesAttemptFromExpiryAndShowsTheWindowWhenAlreadyDue() {
        let expiry = now.addingTimeInterval(600)
        let preview = CodexAutoReset.NextUse.scheduled(expiry: expiry)
        let start = expiry.addingTimeInterval(-300)
        XCTAssertTrue(preview.summary(now: now).contains(Formatters.monthDayTimeLabel(start)))
        XCTAssertTrue(preview.summary(now: now).contains(Formatters.monthDayTimeLabel(expiry)))
        XCTAssertFalse(preview.summary(now: start).contains(Formatters.monthDayTimeLabel(start)))
        XCTAssertTrue(preview.summary(now: start).contains(Formatters.monthDayTimeLabel(expiry)))
    }

    func testPreviewDoesNotWriteSettingsOrAttempts() throws {
        let fixture = try makeFixture()
        let alice = try login("alice")
        fixture.auto.receive(snapshot(card: "codex", login: alice, credits: [credit(at: 200)]))
        fixture.auto.setEnabled(true, for: alice.key)
        let before = fixture.defaults.persistentDomain(forName: fixture.suite) as NSDictionary?

        _ = fixture.auto.nextUse(for: alice.key).summary(now: now)
        _ = fixture.auto.nextUse(for: alice.key)

        XCTAssertEqual(fixture.defaults.persistentDomain(forName: fixture.suite) as NSDictionary?, before)
        XCTAssertNil(fixture.auto.result(for: alice.key))
        XCTAssertFalse(fixture.auto.isPaused(for: alice.key))
    }

    // MARK: - Helpers

    @MainActor private final class Fixture {
        let suite = "EgasuTests.AutoResetPreview.\(UUID())"
        lazy var defaults = UserDefaults(suiteName: suite)!
        var cardEnabled = true
        var auto: CodexAutoReset!
    }

    private struct Login {
        let state: CodexAuthState
        let binding: CodexResetClaimBinding
        let key: String
    }

    private func makeFixture() throws -> Fixture {
        let fixture = Fixture()
        let now = now
        fixture.auto = CodexAutoReset(
            defaults: fixture.defaults,
            now: { now },
            isCardEnabled: { [unowned fixture] _ in fixture.cardEnabled }
        )
        addTeardownBlock { [suite = fixture.suite] in UserDefaults().removePersistentDomain(forName: suite) }
        return fixture
    }

    private func login(_ subject: String, workspace: String = "workspace") throws -> Login {
        let payload = Data(#"{"sub":"\#(subject)"}"#.utf8).base64EncodedString()
        let tokens = CodexTokens(accessToken: "e30.\(payload).fixture", accountID: workspace)
        let state = CodexAuthState(auth: CodexAuth(tokens: tokens), source: .keychain)
        let binding = try XCTUnwrap(CodexResetClaimBinding(authState: state))
        return Login(state: state, binding: binding, key: try XCTUnwrap(binding.verifiedAccountKey))
    }

    private func credit(at seconds: TimeInterval) -> CodexResetCredit {
        .init(id: "credit-\(seconds)", expiry: now.addingTimeInterval(seconds))
    }

    private func snapshot(
        card: String,
        login: Login,
        workspace: String = "workspace",
        credits: [CodexResetCredit]
    ) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(providerID: card, displayName: "Codex", lines: [])
        snapshot.liveQuotaObservedAt = now
        snapshot.codexResetClaimBinding = login.binding
        snapshot.liveQuotaAccountKey = login.key
        snapshot.codexSwitchIdentity = workspace
        snapshot.codexResetCredits = credits
        return snapshot
    }
}
