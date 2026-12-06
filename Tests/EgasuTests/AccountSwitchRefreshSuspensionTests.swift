import XCTest

@testable import Egasu

@MainActor
final class AccountSwitchRefreshSuspensionTests: XCTestCase {
    func testScheduledBatchesSkipManagedAccountsUntilSwitchFinishes() async throws {
        let fixture = try Fixture()
        let release = Gate()
        defer { release.open() }
        let switching = try fixture.startSwitch(release: release)

        await fixture.store.refreshAll(force: true, cadence: .claude)
        await fixture.store.refreshAll(force: true, cadence: .regular)

        XCTAssertEqual(fixture.claude.calls, 0)
        XCTAssertEqual(fixture.codex.calls, 0)
        XCTAssertEqual(fixture.cursor.calls, 1)
        XCTAssertNil(fixture.store.localSnapshots["claude"])
        XCTAssertNil(fixture.store.errorMessage(for: "claude"))
        XCTAssertNil(fixture.store.nextScheduledRefresh(for: .claude, at: .now))

        release.open()
        await switching.value
        await fixture.store.refreshAll(force: true)
        XCTAssertEqual(fixture.claude.calls, 1)
        XCTAssertEqual(fixture.codex.calls, 1)
        XCTAssertEqual(fixture.cursor.calls, 2)
    }

    func testWeeklyTimerFollowUpEndsWithoutRetriesWhileSwitchBlocksIt() async throws {
        let fixture = try Fixture()
        let release = Gate()
        defer { release.open() }
        let switching = try fixture.startSwitch(release: release)
        let followUp = AppContainer.weeklyTimerFollowUp(dataStore: fixture.store, accountSwitch: fixture.switcher)
        let clock = ContinuousClock()
        let started = clock.now

        await followUp("claude") { true }

        // 전환이 이 후속 조회를 기다리므로 1초 간격 재시도 없이 즉시 종료.
        XCTAssertLessThan(clock.now - started, .seconds(1))
        XCTAssertEqual(fixture.claude.calls, 0)

        release.open()
        await switching.value
        await followUp("claude") { true }
        XCTAssertEqual(fixture.claude.calls, 1)
    }

    func testAccountChangeRefreshRemainsAllowedButTimerSuspensionStillApplies() async throws {
        let fixture = try Fixture()
        let release = Gate()
        defer { release.open() }
        let switching = try fixture.startSwitch(release: release)

        for trigger in RefreshTrigger.allCases where trigger != .accountChange {
            let outcome = await fixture.store.refresh(providerID: "claude", force: true, trigger: trigger)
            XCTAssertEqual(outcome, .skipped, "trigger=\(trigger)")
        }
        XCTAssertEqual(fixture.claude.calls, 0)

        await fixture.store.refreshAfterAccountSelection(providerID: "claude", maxAttempts: 1)
        XCTAssertEqual(fixture.claude.calls, 1)
        let snapshot = fixture.store.localSnapshots["claude"]
        fixture.timerRunning = true
        let suspended = await fixture.store.refresh(providerID: "claude", force: true, trigger: .accountChange)
        XCTAssertEqual(suspended, .skipped)
        XCTAssertEqual(fixture.claude.calls, 1)
        XCTAssertEqual(fixture.store.localSnapshots["claude"], snapshot)

        release.open()
        await switching.value
    }

    func testQueuedRefreshRechecksSwitchReservationBeforeStarting() async throws {
        for trigger in [RefreshTrigger.scheduled, .manual] {
            let fixture = try Fixture()
            let acquired = await fixture.queue.acquire("test:block-refresh")
            let ticket = try XCTUnwrap(acquired)
            defer { fixture.queue.finish(ticket) }
            let refresh = Task {
                await fixture.store.refresh(providerID: "claude", force: true, trigger: trigger)
            }
            await waitForPending(in: fixture.queue)
            XCTAssertTrue(fixture.store.isRefreshQueued(for: "claude"))

            let release = Gate()
            defer { release.open() }
            let switching = try fixture.startSwitch(release: release) {
                await fixture.store.waitForAccountRefreshes(providerIDs: ["claude"])
            }
            XCTAssertFalse(fixture.store.isRefreshQueued(for: "claude"))
            fixture.queue.finish(ticket)

            let outcome = await refresh.value
            XCTAssertEqual(outcome, .skipped, "trigger=\(trigger)")
            XCTAssertEqual(fixture.claude.calls, 0)
            XCTAssertTrue(fixture.store.refreshingProviderIDs.isEmpty)
            release.open()
            await switching.value
        }
    }

    func testQueuedAccountChangeRemainsVisibleAndRunsDuringSwitch() async throws {
        let fixture = try Fixture()
        let release = Gate()
        defer { release.open() }
        let switching = try fixture.startSwitch(release: release)
        let acquired = await fixture.queue.acquire("test:block-followup")
        let ticket = try XCTUnwrap(acquired)
        defer { fixture.queue.finish(ticket) }
        let refresh = Task {
            await fixture.store.refreshAfterAccountSelection(providerID: "claude", maxAttempts: 1)
        }
        await waitForPending(in: fixture.queue)
        XCTAssertTrue(fixture.store.isRefreshQueued(for: "claude"))

        fixture.queue.finish(ticket)
        await refresh.value
        XCTAssertEqual(fixture.claude.calls, 1)
        XCTAssertTrue(fixture.switcher.isSwitching)
        release.open()
        await switching.value
    }

    func testIdentityReadRechecksSwitchReservationBeforeReusingCache() async throws {
        let fixture = try Fixture()
        let initial = await fixture.store.refresh(providerID: "claude", force: true)
        XCTAssertEqual(initial, .refreshed)
        let snapshot = fixture.store.localSnapshots["claude"]
        let lookupStarted = expectation(description: "Credential identity read started")
        let identityRelease = Gate()
        defer { identityRelease.open() }
        fixture.claude.beforeIdentity = {
            lookupStarted.fulfill()
            await identityRelease.wait()
        }
        let refresh = Task { await fixture.store.refresh(providerID: "claude") }
        await fulfillment(of: [lookupStarted], timeout: 2)

        let switchRelease = Gate()
        defer { switchRelease.open() }
        let switching = try fixture.startSwitch(release: switchRelease)
        identityRelease.open()
        let outcome = await refresh.value

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(fixture.claude.calls, 1)
        XCTAssertEqual(fixture.store.localSnapshots["claude"], snapshot)
        switchRelease.open()
        await switching.value
    }

    func testBatchSkipsRemainingManagedAccountsWhenSwitchStartsDuringAnotherProvider() async throws {
        let fixture = try Fixture()
        let cursorStarted = expectation(description: "Cursor refresh started")
        let cursorRelease = Gate()
        defer { cursorRelease.open() }
        fixture.cursor.beforeRefresh = {
            cursorStarted.fulfill()
            await cursorRelease.wait()
        }
        let batch = Task { await fixture.store.refreshAll(force: true) }
        await fulfillment(of: [cursorStarted], timeout: 2)
        XCTAssertTrue(fixture.store.isRefreshQueued(for: "claude"))

        let switchRelease = Gate()
        defer { switchRelease.open() }
        let switching = try fixture.startSwitch(release: switchRelease)
        XCTAssertFalse(fixture.store.isRefreshQueued(for: "claude"))
        cursorRelease.open()
        await batch.value

        XCTAssertEqual(fixture.cursor.calls, 1)
        XCTAssertEqual(fixture.claude.calls, 0)
        XCTAssertEqual(fixture.codex.calls, 0)
        switchRelease.open()
        await switching.value
    }

    func testSwitchCompletionWakesScheduleAfterSuccessFailureAndCancellation() async throws {
        let resumed = XCTNSNotificationExpectation(name: WidgetDataStore.refreshScheduleDidChange)
        resumed.expectedFulfillmentCount = 3
        for result in ["success", "failure", "cancelled"] {
            let switcher = AccountSwitchCoordinator()
            var failed = false
            let task = try XCTUnwrap(
                switcher.start(
                    profileID: "target",
                    waitForRefreshes: {},
                    operation: {
                        if result == "failure" { throw CocoaError(.fileWriteUnknown) }
                    },
                    onFailure: { _ in failed = true }
                )
            )
            if result == "cancelled" { task.cancel() }
            await task.value
            XCTAssertFalse(switcher.isSwitching)
            XCTAssertEqual(failed, result != "success")
        }
        await fulfillment(of: [resumed], timeout: 2)
    }

    private func waitForPending(in queue: BackgroundWorkQueue) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while queue.pendingCount != 1, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(queue.pendingCount, 1)
    }

    @MainActor
    private final class Fixture {
        let suite = "EgasuTests.AccountSwitchRefreshSuspension.\(UUID().uuidString)"
        let defaults: UserDefaults
        let queue = BackgroundWorkQueue()
        let switcher = AccountSwitchCoordinator()
        let claude = Runtime(id: "claude")
        let codex = Runtime(id: "codex")
        let cursor = Runtime(id: "cursor")
        let store: WidgetDataStore
        var timerRunning = false

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let providers = [cursor, claude, codex]
            store = WidgetDataStore(
                registry: .from(providers),
                providers: providers,
                cache: ProviderSnapshotCache(userDefaults: defaults, persistsWrites: false),
                defaults: defaults,
                workQueue: queue
            )
            store.isRefreshSuspended = { [weak self] providerID, trigger in
                self?.timerRunning == true || self?.switcher.blocksRefresh(for: providerID, trigger: trigger) == true
            }
        }

        func startSwitch(
            release: Gate,
            waitForRefreshes: @escaping @MainActor () async -> Void = {}
        ) throws -> Task<Void, Never> {
            try XCTUnwrap(
                switcher.start(
                    profileID: "target",
                    waitForRefreshes: waitForRefreshes,
                    operation: { await release.wait() },
                    onFailure: { XCTFail("Unexpected switch failure: \($0)") }
                )
            )
        }

        isolated deinit { defaults.removePersistentDomain(forName: suite) }
    }

    private final class Runtime: CredentialBoundSnapshotProvider {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor] = []
        var calls = 0
        var beforeIdentity: @MainActor () async -> Void = {}
        var beforeRefresh: @MainActor () async -> Void = {}

        init(id: String) {
            provider = Provider(id: id, displayName: id, icon: .providerMark(id))
        }

        func hasLocalCredentials() async -> Bool { true }

        func currentIdentityKey(allowKeychainInteraction: Bool) async -> String? {
            await beforeIdentity()
            return "fixture-account"
        }

        func refresh() async -> ProviderSnapshot {
            calls += 1
            await beforeRefresh()
            var snapshot = ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: [])
            snapshot.producedByIdentityKey = "fixture-account"
            return snapshot
        }
    }

    @MainActor
    private final class Gate {
        private var opened = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !opened else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }
}
