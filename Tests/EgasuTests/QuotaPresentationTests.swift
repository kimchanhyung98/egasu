import XCTest

@testable import Egasu

@MainActor
final class QuotaPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Runtime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var snapshot: ProviderSnapshot

        init(provider: Provider, descriptors: [WidgetDescriptor]) {
            self.provider = provider
            self.widgetDescriptors = descriptors
            self.snapshot = ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: [])
        }

        func refresh() async -> ProviderSnapshot { snapshot }

        func setUsage(_ used: Double, reset: Date?, period: Int = MetricPeriod.sessionMs) {
            snapshot = ProviderSnapshot(
                providerID: provider.id,
                displayName: provider.displayName,
                lines: [
                    .progress(
                        label: "Session",
                        used: used,
                        limit: 100,
                        format: .percent,
                        resetsAt: reset,
                        periodDurationMs: period
                    )
                ]
            )
        }
    }

    private final class Recorder {
        var titles: [String] = []
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "QuotaPresentationTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testClaudeSessionSignalSurvivesStoreResolutionAndSoftLimitSettings() async throws {
        for cardID in ["claude", "claude@profile-work"] {
            let provider = ClaudeProvider(provider: ClaudeProvider.makeProvider(id: cardID))
            let session = try XCTUnwrap(provider.widgetDescriptors.first { $0.id == "\(cardID).session" })
            let weekly = try XCTUnwrap(provider.widgetDescriptors.first { $0.id == "\(cardID).weekly" })
            let runtime = Runtime(provider: provider.provider, descriptors: provider.widgetDescriptors)
            let defaults = makeDefaults()
            let softLimit = SoftLimitSettingsStore(defaults: defaults, labsAvailable: true)
            softLimit.enabled = true
            softLimit.window = .all
            softLimit.thresholdPercent = 90
            let store = WidgetDataStore(
                registry: WidgetRegistry.from([runtime]),
                providers: [runtime],
                cache: ProviderSnapshotCache(userDefaults: defaults),
                defaults: defaults,
                softLimitSettings: { softLimit },
                providerIdentityKeys: [cardID: "account"]
            )
            XCTAssertFalse(store.data(for: session).hasData)
            XCTAssertFalse(store.data(for: session).isFreshSessionWindow(now: now))
            XCTAssertTrue(session.softLimitWindows.isEmpty)
            XCTAssertNil(weekly.sample.sessionStartSignal)

            for reset in [nil, now.addingTimeInterval(9_000)] {
                runtime.setUsage(0, reset: reset)
                await store.refresh(providerID: cardID, force: true)
                for mode in [WidgetDisplayMode.used, .remaining] {
                    store.meterStyle = mode
                    let data = store.data(for: session)
                    XCTAssertEqual(data.providerID, cardID)
                    XCTAssertEqual(data.used, 0)
                    XCTAssertEqual(data.sessionStartSignal, .missingResetDate)
                    XCTAssertEqual(data.isFreshSessionWindow(now: now), reset == nil)
                    XCTAssertEqual(data.hasResetLabel(now: now), reset != nil)
                    XCTAssertNil(data.softLimitUsedFraction)
                    XCTAssertNil(data.softLimitMarkerFraction)
                    XCTAssertEqual(data.meterState(now: now), .level(.normal))
                    XCTAssertNil(data.paceTick(for: data.meterState(now: now), now: now))
                }
                XCTAssertEqual(
                    store.accountStatus(for: cardID, localState: .ready(identityKey: "account", label: nil)),
                    .ready
                )
            }

            let lastGood = store.localSnapshots[cardID]
            runtime.snapshot = .error(provider: runtime.provider, error: ClaudeUsageError.connectionFailed)
            await store.refresh(providerID: cardID, force: true)
            XCTAssertEqual(store.localSnapshots[cardID], lastGood)
            XCTAssertTrue(store.data(for: session).hasResetLabel(now: now))
            XCTAssertEqual(
                store.accountStatus(for: cardID, localState: .ready(identityKey: "account", label: nil)),
                .refreshFailed(ClaudeUsageError.connectionFailed.localizedDescription)
            )
        }
    }

    func testZeroUsageRearmsBurningFastWithoutRepeatingOnTimeExtension() async {
        let provider = Provider(id: "fixture", displayName: "Fixture", icon: .providerMark("codex"))
        let descriptor = WidgetDescriptor.percent(id: "fixture.session", provider: provider, title: "Session")
            .supportingSoftLimit(.weekly)
        let runtime = Runtime(provider: provider, descriptors: [descriptor])
        let defaults = makeDefaults()
        let notifications = NotificationSettingsStore(defaults: defaults)
        notifications.warning = true
        notifications.closeToRunningOut = true
        let softLimit = SoftLimitSettingsStore(defaults: defaults, labsAvailable: true)
        softLimit.enabled = true
        softLimit.window = .weekly
        let recorder = Recorder()
        let store = WidgetDataStore(
            registry: WidgetRegistry.from([runtime]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults),
            defaults: defaults,
            notificationSettings: { notifications },
            softLimitSettings: { softLimit },
            postNotification: { _, title, _, _, _ in
                recorder.titles.append(title)
                return true
            }
        )
        let reset = now.addingTimeInterval(Double(MetricPeriod.weekMs) / 2_000)
        // 실제 0 회복과 속도 회복 모두 다음 소진 알림을 허용 — 첫 관측은 기준선만 기록.
        for (used, expectedCount) in [(0.0, 0), (60.0, 1), (0.0, 1), (60.0, 2), (30.0, 2), (60.0, 3)] {
            runtime.setUsage(used, reset: reset, period: MetricPeriod.weekMs)
            await store.refresh(providerID: provider.id, force: true)
            await store.evaluateNotifications(now: now)
            XCTAssertEqual(store.data(for: descriptor).softLimitUsedFraction, 0.9)
            XCTAssertEqual(recorder.titles.count, expectedCount)
        }
        XCTAssertEqual(recorder.titles, ["Burning Fast", "Burning Fast", "Burning Fast"], "남은 양이 30% 위라 Warning은 없음")

        runtime.setUsage(60, reset: reset.addingTimeInterval(2), period: MetricPeriod.weekMs)
        await store.refresh(providerID: provider.id, force: true)
        await store.evaluateNotifications(now: now)
        XCTAssertEqual(recorder.titles.count, 3, "기존 초기화 시각 전 시각 연장만으로는 반복하지 않음")
    }
}
