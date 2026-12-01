import CryptoKit
import Observation
import XCTest
import os

@testable import Egasu

/// 계정 전환 중 레이아웃 이전이 중단돼도 다음 실행 결과가 중단 없는 이전과 같은지 확인.
@MainActor
final class LayoutAccountRemapJournalTests: XCTestCase {
    private let original = ["codex": "a", "codex@profile-b": "b"]
    private let switched = ["codex": "b", "codex@profile-a": "a"]

    func testInterruptedAccountSwitchMatchesAnUninterruptedOneAfterRelaunch() throws {
        for legacy in [false, true] {
            let seed = try initialLayout(legacy: legacy)
            let attempted = InterruptingDefaults.attemptedWrites(seed: seed) {
                LayoutPersistence(defaults: $0, storageKey: "layout")
                    .reconcileAccountProfiles(switched, registry: .mock)
            }
            XCTAssertGreaterThan(attempted, 3, "legacy=\(legacy)")

            for relaunch in [switched, original] {
                // 원본 기록 삭제 전 중단은 전환 전 상태에서, 끝까지 마친 전환은 그 결과에서 다시 적용.
                let resumed = reconciledLayout(seed: seed, mappings: [relaunch])
                let completed = reconciledLayout(seed: seed, mappings: [switched, relaunch])
                for budget in 0...attempted {
                    let expected = budget == attempted ? completed : resumed
                    let suite = makeSuite(seed: seed)
                    let interrupted = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
                    interrupted.remainingWrites = budget
                    LayoutPersistence(defaults: interrupted, storageKey: "layout")
                        .reconcileAccountProfiles(switched, registry: .mock)

                    let relaunched = try XCTUnwrap(UserDefaults(suiteName: suite))
                    LayoutPersistence(defaults: relaunched, storageKey: "layout")
                        .reconcileAccountProfiles(relaunch, registry: .mock)

                    XCTAssertEqual(
                        layoutDomain(suite),
                        expected,
                        "legacy=\(legacy) relaunch=\(relaunch) writes=\(budget)/\(attempted)"
                    )
                }
            }
        }
    }

    func testInterruptedRestoreResumesOnTheNextLaunch() throws {
        for legacy in [false, true] {
            let seed = try initialLayout(legacy: legacy)
            let expected = reconciledLayout(seed: seed, mappings: [switched])
            for restoreBudget in 0...12 {
                let suite = makeSuite(seed: seed)
                // 일부 설정만 옮긴 첫 중단 뒤, 다음 실행의 복원 도중 다시 중단.
                for budget in [3, restoreBudget] {
                    let interrupted = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
                    interrupted.remainingWrites = budget
                    LayoutPersistence(defaults: interrupted, storageKey: "layout")
                        .reconcileAccountProfiles(switched, registry: .mock)
                }
                LayoutPersistence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), storageKey: "layout")
                    .reconcileAccountProfiles(switched, registry: .mock)

                XCTAssertEqual(layoutDomain(suite), expected, "legacy=\(legacy) restoreWrites=\(restoreBudget)")
            }
        }
    }

    func testJournalCoversEveryLayoutKeyAnAccountSwitchWrites() throws {
        for legacy in [false, true] {
            let suite = makeSuite(seed: try initialLayout(legacy: legacy))
            let recording = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
            let persistence = LayoutPersistence(defaults: recording, storageKey: "layout")

            XCTAssertTrue(persistence.reconcileAccountProfiles(switched, registry: .mock))

            let journal = "layout.accountRemapJournal"
            let begin = try XCTUnwrap(recording.writtenKeys.firstIndex(of: journal), "legacy=\(legacy)")
            let written = Set(recording.writtenKeys[(begin + 1)...])
            let moved = written.subtracting([journal, "layout.accountProfilesByCard"])
            XCTAssertFalse(moved.isEmpty, "legacy=\(legacy)")
            XCTAssertEqual(moved.subtracting(persistence.accountRemapKeys), [], "legacy=\(legacy)")
            XCTAssertNil(layoutDomain(suite)[journal])
        }
    }

    func testUnreadableJournalKeepsTheLayoutAndPausesAccountMoves() throws {
        let seed = try initialLayout(legacy: false)
        var corrupted = seed
        corrupted["layout.accountRemapJournal"] = "invalid"
        let suite = makeSuite(seed: corrupted)
        let before = layoutDomain(suite)
        let recording = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
        let persistence = LayoutPersistence(defaults: recording, storageKey: "layout")

        XCTAssertFalse(persistence.reconcileAccountProfiles(switched, registry: .mock))

        XCTAssertTrue(persistence.hasUnresolvedProfileMapping)
        XCTAssertTrue(persistence.hasUnreadableAccountRemapJournal)
        XCTAssertEqual(recording.writtenKeys, [])
        XCTAssertEqual(layoutDomain(suite), before)

        // 기록을 복구하면 다음 재조정에서 이동 재개.
        UserDefaults(suiteName: suite)?.removeObject(forKey: "layout.accountRemapJournal")
        XCTAssertTrue(persistence.reconcileAccountProfiles(switched, registry: .mock))
        XCTAssertFalse(persistence.hasUnresolvedProfileMapping)
        XCTAssertFalse(persistence.hasUnreadableAccountRemapJournal)
        XCTAssertEqual(layoutDomain(suite), reconciledLayout(seed: seed, mappings: [switched]))
    }

    func testUnreadableJournalMappingPreservesEveryStoredValueAndPausesAccountMoves() throws {
        let invalidMappings: [Any?] = [
            nil, "invalid-storage-type", Data("invalid-json".utf8), try JSONEncoder().encode(["codex": 1]),
        ]
        for (index, mapping) in invalidMappings.enumerated() {
            var seed = try initialLayout(legacy: false)
            var journal: [String: Any] = ["values": ["layout.disabledMetrics": ["codex.session"]]]
            if let mapping { journal["mapping"] = mapping }
            seed["layout.accountRemapJournal"] = journal
            let suite = makeSuite(seed: seed)
            let before = layoutDomain(suite)
            let recording = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
            let persistence = LayoutPersistence(defaults: recording, storageKey: "layout")

            XCTAssertFalse(persistence.reconcileAccountProfiles(switched, registry: .mock), "mapping=\(index)")

            XCTAssertTrue(persistence.hasUnresolvedProfileMapping, "mapping=\(index)")
            XCTAssertTrue(persistence.hasUnreadableAccountRemapJournal, "mapping=\(index)")
            XCTAssertEqual(recording.writtenKeys, [], "mapping=\(index)")
            XCTAssertEqual(layoutDomain(suite), before, "mapping=\(index)")
        }
    }

    func testLayoutStoreReportsUnreadableJournalAfterLaunchAndRelaunch() throws {
        var seed = try initialLayout(legacy: false)
        let invalidJournal = Data("invalid-journal".utf8)
        seed["layout.accountRemapJournal"] = invalidJournal
        let suite = makeSuite(seed: seed)

        for _ in 0..<2 {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let store = LayoutStore(
                registry: .mock,
                defaults: defaults,
                storageKey: "layout",
                profileIDsByCardID: switched
            )

            XCTAssertTrue(store.hasUnreadableAccountRemapJournal)
            XCTAssertEqual(defaults.data(forKey: "layout.accountRemapJournal"), invalidJournal)
            XCTAssertEqual(
                defaults.data(forKey: "layout.accountProfilesByCard"),
                seed["layout.accountProfilesByCard"] as? Data
            )
        }
    }

    func testLayoutStoreObservesUnreadableJournalWithoutRegistryChangesAndClearsAfterRecovery() throws {
        let seed = try initialLayout(legacy: false)
        let suite = makeSuite(seed: seed)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            profileIDsByCardID: original
        )
        XCTAssertFalse(store.hasUnreadableAccountRemapJournal)

        let reported = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.hasUnreadableAccountRemapJournal
        } onChange: {
            reported.withLock { $0 = true }
        }
        defaults.set("invalid", forKey: "layout.accountRemapJournal")
        store.replaceRegistry(.mock, profileIDsByCardID: original)

        XCTAssertTrue(store.hasUnreadableAccountRemapJournal)
        XCTAssertTrue(reported.withLock { $0 })
        XCTAssertEqual(defaults.string(forKey: "layout.accountRemapJournal"), "invalid")

        let cleared = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.hasUnreadableAccountRemapJournal
        } onChange: {
            cleared.withLock { $0 = true }
        }
        defaults.set(
            [
                "values": seed.filter { $0.key != "layout.accountProfilesByCard" },
                "mapping": try XCTUnwrap(seed["layout.accountProfilesByCard"]),
            ],
            forKey: "layout.accountRemapJournal"
        )
        store.replaceRegistry(.mock, profileIDsByCardID: original)

        XCTAssertFalse(store.hasUnreadableAccountRemapJournal)
        XCTAssertTrue(cleared.withLock { $0 })
        XCTAssertNil(defaults.object(forKey: "layout.accountRemapJournal"))
        XCTAssertFalse(store.isMetricEnabled("codex.weekly"))
        XCTAssertTrue(store.isMetricPinned("codex.session"))
    }

    func testUnreadableJournalNoticeUpdatesWhileUpstreamImportIsPending() throws {
        let journalKey = "openusage.layout.v1.accountRemapJournal"
        let suite = makeSuite(seed: [
            SettingsMigrator.upstreamLayoutImportPendingKey: true, journalKey: "invalid",
        ])
        let defaults = try XCTUnwrap(InterruptingDefaults(suiteName: suite))
        let before = try XCTUnwrap(defaults.persistentDomain(forName: suite)) as NSDictionary
        let store = LayoutStore(registry: .mock, defaults: defaults, profileIDsByCardID: original)

        XCTAssertTrue(store.hasUnreadableAccountRemapJournal)
        XCTAssertEqual(defaults.writtenKeys, [])
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before)

        UserDefaults(suiteName: suite)?.removeObject(forKey: journalKey)
        store.replaceRegistry(.mock, profileIDsByCardID: original)

        XCTAssertFalse(store.hasUnreadableAccountRemapJournal)
        XCTAssertTrue(defaults.bool(forKey: SettingsMigrator.upstreamLayoutImportPendingKey))
        XCTAssertEqual(defaults.writtenKeys, [])
    }

    func testUnreadableProfileMappingDoesNotReportAnUnreadableJournal() throws {
        var seed = try initialLayout(legacy: false)
        seed["layout.accountProfilesByCard"] = Data("invalid-mapping".utf8)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: makeSuite(seed: seed)))
        let store = LayoutStore(
            registry: .mock,
            defaults: defaults,
            storageKey: "layout",
            profileIDsByCardID: switched
        )

        XCTAssertFalse(store.hasUnreadableAccountRemapJournal)
        XCTAssertEqual(defaults.data(forKey: "layout.accountProfilesByCard"), Data("invalid-mapping".utf8))
    }

    // MARK: - Helpers

    /// 두 계정의 숨김·순서·고정·별표·첫 레이아웃 기록. 구형 저장 방식은 배치와 보류 표시 선택 사용.
    private func initialLayout(legacy: Bool) throws -> [String: Any] {
        let encoder = JSONEncoder()
        var seed: [String: Any] = [
            "layout.accountProfilesByCard": try encoder.encode(original),
            "layout.metricOrderByProvider": try encoder.encode([
                "codex": ["codex.session", "codex.weekly", "codex.today"],
                "codex@profile-b": ["codex@profile-b.weekly", "codex@profile-b.session"],
            ]),
            "layout.priorityPins": ["codex.session", "codex@profile-b.weekly"],
            "layout.declinedMenuBarStars": ["codex.weekly", "codex@profile-b.session"],
            "layout.seededCards": ["codex", "codex@profile-b"],
        ]
        if legacy {
            seed["layout"] = try encoder.encode([
                PlacedWidget(descriptorID: "codex.session"), PlacedWidget(descriptorID: "codex@profile-b.weekly"),
            ])
            seed["layout.deferredVisibility"] = ["codex.weekly": false, "codex@profile-b.session": true]
        } else {
            seed["layout.disabledMetrics"] = ["codex.today", "codex.weekly", "codex@profile-b.session"]
        }
        return seed
    }

    private func reconciledLayout(seed: [String: Any], mappings: [[String: String]]) -> NSDictionary {
        let suite = makeSuite(seed: seed)
        for mapping in mappings {
            LayoutPersistence(defaults: UserDefaults(suiteName: suite)!, storageKey: "layout")
                .reconcileAccountProfiles(mapping, registry: .mock)
        }
        return layoutDomain(suite)
    }

    /// JSON 저장값은 키 순서와 무관하게 비교하도록 객체로 변환.
    /// 순서 근거는 집합 인코딩 순서가 실행마다 달라 지문 일치 여부와 정렬한 근거로 비교.
    private func layoutDomain(_ suite: String) -> NSDictionary {
        let domain = UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]
        var normalized: [String: Any] = [:]
        for (key, value) in domain where key.hasPrefix("layout") {
            if key == "layout.migrationOrderWrites", let data = value as? Data,
                let writes = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]]
            {
                normalized[key] = writes.reduce(into: [String: Any]()) { result, write in
                    let stored = (domain[write.key] as? Data).map { Data(SHA256.hash(data: $0)).base64EncodedString() }
                    result[write.key] = write.value.map { entry -> [String: Any] in
                        let evidence = entry["evidence"] as? [String: Any] ?? [:]
                        return [
                            "matchesStoredOrder": entry["digest"] as? String == stored,
                            "cards": (evidence["cards"] as? [String] ?? []).sorted(),
                            "metrics": (evidence["metrics"] as? [String] ?? []).sorted(),
                        ]
                    }
                }
            } else if let data = value as? Data, let object = try? JSONSerialization.jsonObject(with: data) {
                normalized[key] = object
            } else {
                normalized[key] = value
            }
        }
        return normalized as NSDictionary
    }

    private func makeSuite(seed: [String: Any]) -> String {
        let suite = "EgasuTests.LayoutAccountRemapJournal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        for (key, value) in seed { defaults.set(value, forKey: key) }
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return suite
    }
}

/// 정해진 수의 쓰기만 반영하고 이후 쓰기를 버려 쓰기 도중의 비정상 종료를 재현.
private final class InterruptingDefaults: UserDefaults, @unchecked Sendable {
    var remainingWrites = Int.max
    private(set) var attemptedWrites = 0
    private(set) var writtenKeys: [String] = []

    override func set(_ value: Any?, forKey defaultName: String) {
        guard consumeWrite(defaultName) else { return }
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        guard consumeWrite(defaultName) else { return }
        super.removeObject(forKey: defaultName)
    }

    private func consumeWrite(_ key: String) -> Bool {
        attemptedWrites += 1
        writtenKeys.append(key)
        guard remainingWrites > 0 else { return false }
        remainingWrites -= 1
        return true
    }

    @MainActor
    static func attemptedWrites(seed: [String: Any], _ run: (UserDefaults) -> Void) -> Int {
        let suite = "EgasuTests.LayoutAccountRemapJournal.count.\(UUID().uuidString)"
        let plain = UserDefaults(suiteName: suite)!
        plain.removePersistentDomain(forName: suite)
        defer { plain.removePersistentDomain(forName: suite) }
        for (key, value) in seed { plain.set(value, forKey: key) }
        let counting = InterruptingDefaults(suiteName: suite)!
        run(counting)
        return counting.attemptedWrites
    }
}
