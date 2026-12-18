import XCTest

@testable import Egasu

@MainActor
final class FailureBackoffTests: XCTestCase {
    func testFailedProviderIsNotReprobedWithinBackoffWindow() async {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let runtime = makeFailingRuntime()
        let store = makeStore(runtime: runtime, clock: { clock })

        // 첫 wake: probe 실패
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)
        XCTAssertNotNil(store.errorMessage(for: runtime.provider.id))

        // backoff window 내 연속 wake는 재probe 금지
        clock = clock.addingTimeInterval(5)
        await store.refreshAll()
        clock = clock.addingTimeInterval(5)
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)

        // window 경과 후 정상 cadence로 재시도
        clock = clock.addingTimeInterval(60)
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 2)
    }

    func testManualForceRefreshBypassesFailureBackoff() async {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let runtime = makeFailingRuntime()
        let store = makeStore(runtime: runtime, clock: { clock })

        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)

        // ⌘R / footer refresh — auth 수정 직후 즉시 재시도
        clock = clock.addingTimeInterval(1)
        await store.refreshAll(force: true)
        XCTAssertEqual(runtime.refreshCount, 2)
    }

    func testSuccessClearsBackoffSoLaterWakesAreNotSuppressed() async {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptor = WidgetDescriptor(
            id: "devin.weekly",
            providerID: provider.id,
            metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 0, limit: 100)
        )
        // 의도적으로 stale한 success snapshot — snapshot cache가 backoff 동작을 가리지 않도록
        let okSnapshot = ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.progress(label: "Weekly quota", used: 12, limit: 100, format: .percent)],
            refreshedAt: Date(timeIntervalSince1970: 0)
        )
        let runtime = SequenceProviderRuntime(
            provider: provider,
            descriptors: [descriptor],
            snapshots: [.error(provider: provider, message: "Not logged in"), okSnapshot]
        )
        let store = makeStore(provider: provider, descriptor: descriptor, runtime: runtime, clock: { clock })

        await store.refreshAll()  // pass 1: 실패 → +60s까지 backoff
        XCTAssertEqual(runtime.refreshCount, 1)

        clock = clock.addingTimeInterval(1)
        await store.refreshAll(force: true)  // pass 2: window 내 forced success → backoff 해제
        XCTAssertEqual(runtime.refreshCount, 2)
        XCTAssertNil(store.errorMessage(for: provider.id))

        // pass 3은 원래 60s window 내 — probe 성공이 recovery 시 backoff 해제를 증명
        clock = clock.addingTimeInterval(1)
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 3)
    }

    func testClearingBackoffAllowsImmediateReprobe() async {
        // re-enable 경로 — backoff 해제 직후 바로 probe 가능해야 5분 heartbeat까지 stale data에 갇히지 않음
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let runtime = makeFailingRuntime()
        let store = makeStore(runtime: runtime, clock: { clock })

        await store.refreshAll()  // 실패 → backoff
        XCTAssertEqual(runtime.refreshCount, 1)

        clock = clock.addingTimeInterval(5)
        await store.refreshAll()  // window 내 → 억제
        XCTAssertEqual(runtime.refreshCount, 1)

        store.clearFailureBackoff(for: runtime.provider.id)
        await store.refreshAll()  // backoff 해제 → 즉시 probe
        XCTAssertEqual(runtime.refreshCount, 2)
    }

    func testOnlyAClaudeOrCodexKeychainFailureAsksForApprovalFromFix() async {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let keychainFailure = KeychainError.readFailed("Couldn't read the saved account from Keychain (status -25293).")
        let providers = [
            Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude")),
            Provider(id: "codex@profile-work", displayName: "Codex", icon: .providerMark("codex")),
        ]
        for provider in providers {
            let runtime = SequenceProviderRuntime(
                provider: provider,
                descriptors: [weeklyDescriptor(provider)],
                snapshots: [
                    .error(provider: provider, error: keychainFailure),
                    .error(provider: provider, message: "Not logged in", category: .notLoggedIn),
                    ProviderSnapshot(
                        providerID: provider.id,
                        displayName: provider.displayName,
                        lines: [.progress(label: "Weekly quota", used: 12, limit: 100, format: .percent)],
                        refreshedAt: Date(timeIntervalSince1970: 0)
                    ),
                ]
            )
            let store = makeStore(runtime: runtime, clock: { clock })

            await store.refreshAll()
            XCTAssertTrue(store.needsKeychainApproval(provider.id), provider.id)

            clock = clock.addingTimeInterval(1)
            await store.refreshAll(force: true)
            XCTAssertNotNil(store.errorMessage(for: provider.id), provider.id)
            XCTAssertFalse(store.needsKeychainApproval(provider.id), provider.id)

            clock = clock.addingTimeInterval(1)
            await store.refreshAll(force: true)
            XCTAssertNil(store.errorMessage(for: provider.id), provider.id)
            XCTAssertFalse(store.needsKeychainApproval(provider.id), provider.id)
        }

        let devin = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let devinRuntime = CountingProviderRuntime(
            provider: devin,
            descriptors: [weeklyDescriptor(devin)],
            snapshot: .error(provider: devin, error: keychainFailure)
        )
        let devinStore = makeStore(runtime: devinRuntime, clock: { clock })
        await devinStore.refreshAll()
        clock = clock.addingTimeInterval(1)
        await devinStore.refreshAll(force: true)
        XCTAssertFalse(devinStore.needsKeychainApproval(devin.id), "다른 프로바이더는 재시도해도 승인 창이 뜨지 않아 계정 상세로 안내")
    }

    // MARK: - Helpers

    private func weeklyDescriptor(_ provider: Provider) -> WidgetDescriptor {
        WidgetDescriptor(
            id: "\(provider.id).weekly",
            providerID: provider.id,
            metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 0, limit: 100)
        )
    }

    func testServerRetryTimeHoldsAutomaticRefreshButNotManualRefresh() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        let runtime = makeFailingRuntime(serverRetryAt: start.addingTimeInterval(600))
        let store = makeStore(runtime: runtime, clock: { clock })

        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)
        XCTAssertEqual(store.scheduledRefreshDate(for: runtime.provider.id), start.addingTimeInterval(600))

        let retryTime = Formatters.monthDayTimeLabel(start.addingTimeInterval(600))
        XCTAssertTrue(store.headerNotice(for: runtime.provider.id)?.contains(retryTime) == true)

        // 일반 실패 대기 60초가 지나도 서버가 지정한 시각 전에는 자동 조회 보류
        clock = start.addingTimeInterval(120)
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 1)

        await store.refreshAll(force: true, trigger: .manual)
        XCTAssertEqual(runtime.refreshCount, 2)

        clock = start.addingTimeInterval(601)
        XCTAssertEqual(store.headerNotice(for: runtime.provider.id), store.errorMessage(for: runtime.provider.id))
        await store.refreshAll()
        XCTAssertEqual(runtime.refreshCount, 3)
    }

    func testServerRetryTimeIsCappedAtOneHourAndPastTimesUseTheDefaultWait() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for (retryAt, reprobeAfter) in [
            (start.addingTimeInterval(7_200), ProviderRefreshSchedule.maximumServerRetryWait),
            (start.addingTimeInterval(-10), ProviderRefreshSchedule.failureRetryBackoff),
        ] {
            var clock = start
            let runtime = makeFailingRuntime(serverRetryAt: retryAt)
            let store = makeStore(runtime: runtime, clock: { clock })
            await store.refreshAll()

            clock = start.addingTimeInterval(reprobeAfter - 1)
            await store.refreshAll()
            XCTAssertEqual(runtime.refreshCount, 1, "\(retryAt)")

            clock = start.addingTimeInterval(reprobeAfter + 1)
            await store.refreshAll()
            XCTAssertEqual(runtime.refreshCount, 2, "\(retryAt)")
        }
    }

    func testLaterFailureInvalidatesAnEarlierLoginCheckEvenWhenTheDeadlineStaysTheSame() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = ProviderRefreshSchedule(now: { now }, monotonicNow: { 0 })
        let deadline = now.addingTimeInterval(600)
        let identity = Data("login".utf8)
        schedule.failed("copilot", serverRetryAt: deadline, identity: identity)
        let previous = try XCTUnwrap(schedule.activeServerRetry(for: "copilot"))

        schedule.failed("copilot", serverRetryAt: now.addingTimeInterval(300), identity: identity)

        let current = try XCTUnwrap(schedule.activeServerRetry(for: "copilot"))
        XCTAssertEqual(current.deadline, deadline)
        XCTAssertEqual(current.identity, identity)
        XCTAssertNotEqual(previous, current)
    }

    func testServerRetryTimeIsRecappedAfterClockChangeAndClearedWithFailureBackoff() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        let schedule = ProviderRefreshSchedule(now: { clock }, monotonicNow: { 0 })
        schedule.failed("copilot", serverRetryAt: start.addingTimeInterval(600))

        // 시계가 하루 뒤로 가도 서버 지정 대기는 새 시각 기준 최대 1시간
        let earlier = start.addingTimeInterval(-86_400)
        clock = earlier
        schedule.rebase(providerIDs: ["copilot"], at: earlier, clockChangedAt: 0)
        clock = earlier.addingTimeInterval(ProviderRefreshSchedule.maximumServerRetryWait - 1)
        XCTAssertTrue(schedule.isBackedOff("copilot", force: false))
        XCTAssertFalse(schedule.isBackedOff("copilot", force: true))
        clock = earlier.addingTimeInterval(ProviderRefreshSchedule.maximumServerRetryWait + 1)
        XCTAssertFalse(schedule.isBackedOff("copilot", force: false))

        // 재활성화·자격 증명 교체의 대기 해제는 서버 지정 대기에도 적용
        clock = start
        schedule.failed("copilot", serverRetryAt: start.addingTimeInterval(600))
        schedule.clear("copilot")
        XCTAssertFalse(schedule.isBackedOff("copilot", force: false))

        schedule.failed("copilot", serverRetryAt: start.addingTimeInterval(600))
        schedule.succeeded(
            ProviderSnapshot(providerID: "copilot", displayName: "Copilot", lines: []),
            trigger: .scheduled,
            unresolvedIdentity: false
        )
        XCTAssertFalse(schedule.isBackedOff("copilot", force: false))
    }

    private func makeFailingRuntime(serverRetryAt: Date? = nil) -> CountingProviderRuntime {
        let provider = Provider(id: "devin", displayName: "Devin", icon: .providerMark("devin"))
        let descriptor = WidgetDescriptor(
            id: "devin.weekly",
            providerID: provider.id,
            metricLabel: "Weekly quota",
            sample: WidgetData(title: "Weekly", icon: provider.icon, kind: .percent, used: 0, limit: 100)
        )
        var snapshot = ProviderSnapshot.error(provider: provider, message: "Not logged in")
        snapshot.failureRetryAt = serverRetryAt
        return CountingProviderRuntime(provider: provider, descriptors: [descriptor], snapshot: snapshot)
    }

    private func makeStore(
        runtime: some ProviderRuntime,
        clock: @escaping () -> Date
    ) -> WidgetDataStore {
        makeStore(provider: runtime.provider, descriptor: runtime.widgetDescriptors[0], runtime: runtime, clock: clock)
    }

    private func makeStore(
        provider: Provider,
        descriptor: WidgetDescriptor,
        runtime: some ProviderRuntime,
        clock: @escaping () -> Date
    ) -> WidgetDataStore {
        let suite = makeUserDefaults("backoff")
        return WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [descriptor]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: suite, storageKey: "snapshots", ttl: 600, now: clock),
            defaults: suite,
            now: clock
        )
    }

    private func makeUserDefaults(_ name: String) -> UserDefaults {
        let suiteName = "EgasuTests.Backoff.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

/// 호출마다 다른 snapshot 반환(마지막 반복) — 실패 후 회복하는 provider 모델링용
@MainActor
final class SequenceProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    private let snapshots: [ProviderSnapshot]
    private(set) var refreshCount = 0

    init(provider: Provider, descriptors: [WidgetDescriptor], snapshots: [ProviderSnapshot]) {
        self.provider = provider
        self.widgetDescriptors = descriptors
        self.snapshots = snapshots
    }

    func refresh() async -> ProviderSnapshot {
        let snapshot = snapshots[min(refreshCount, snapshots.count - 1)]
        refreshCount += 1
        return snapshot
    }
}
