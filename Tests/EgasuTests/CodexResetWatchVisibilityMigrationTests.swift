import XCTest

@testable import Egasu

/// 켜짐 목록 시절 기본 꺼짐이던 Codex Reset Watch의 업그레이드 후 표시
@MainActor
final class CodexResetWatchVisibilityMigrationTests: XCTestCase {
    private let legacyCodexPlaced = [
        "codex.session", "codex.weekly", "codex.trend", "codex.rateLimitResets", "codex.today",
    ]
    private let legacyCodexOrder = [
        "codex.session", "codex.weekly", "codex.trend", "codex.resetWatch", "codex.rateLimitResets", "codex.today",
        "codex.yesterday",
    ]

    // MARK: - 켜짐 목록에서 직접 업그레이드

    func testDirectLegacyUpgradeShowsResetWatchAndKeepsHiddenMetrics() throws {
        let (defaults, domain) = makeDefaults("DirectLegacy")
        defer { defaults.removePersistentDomain(forName: domain) }
        try saveLegacyLayout(in: defaults)

        let store = LayoutStore(registry: .codexOnly, defaults: defaults, storageKey: "layout")

        XCTAssertTrue(store.isMetricEnabled("codex.resetWatch"))
        XCTAssertTrue(store.isMetricEnabled("codex.session"))
        XCTAssertFalse(store.isMetricEnabled("codex.yesterday"), "켜짐 목록에 없던 다른 지표는 숨김 유지")
    }

    func testDirectLegacyUpgradeWithSeededDefaultsShowsResetWatch() throws {
        let (defaults, domain) = makeDefaults("DirectLegacySeeded")
        defer { defaults.removePersistentDomain(forName: domain) }
        try saveLegacyLayout(in: defaults)
        let seeded = try JSONEncoder().encode(DefaultLayout.migrationBaselineMetricIDs)
        defaults.set(seeded, forKey: "layout.seededDefaults")

        let store = LayoutStore(registry: .codexOnly, defaults: defaults, storageKey: "layout")

        XCTAssertTrue(store.isMetricEnabled("codex.resetWatch"))
        XCTAssertFalse(store.isMetricEnabled("codex.yesterday"), "켜짐 목록에 없던 다른 지표는 숨김 유지")
    }

    // MARK: - 이미 숨김 목록으로 이전한 설치 (v4)

    func testV4ShowsResetWatchHiddenByLegacyConversion() throws {
        let (defaults, domain) = makeDefaults("V4Restore")
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(3, forKey: SettingsMigrator.schemaVersionKey)
        try savePlaced(legacyCodexPlaced, in: defaults)
        defaults.set(["codex.resetWatch", "codex.spark", "codex.yesterday"], forKey: Self.disabledKey)

        XCTAssertEqual(SettingsMigrator.migrate(defaults: defaults, domainName: domain), 4)

        XCTAssertEqual(defaults.stringArray(forKey: Self.disabledKey), ["codex.spark", "codex.yesterday"])
    }

    func testV4KeepsResetWatchHiddenAfterLegacyListShowedIt() throws {
        let (defaults, domain) = makeDefaults("V4LaterHidden")
        defer { defaults.removePersistentDomain(forName: domain) }
        try savePlaced(legacyCodexPlaced + ["codex@profile-work.resetWatch"], in: defaults)
        defaults.set(["codex.resetWatch", "codex.spark"], forKey: Self.disabledKey)

        SettingsSchema.restoreLegacyHiddenResetWatch(defaults)

        XCTAssertEqual(defaults.stringArray(forKey: Self.disabledKey), ["codex.resetWatch", "codex.spark"])
    }

    func testV4KeepsResetWatchHiddenWithoutLegacyList() {
        let (defaults, domain) = makeDefaults("V4NoLegacy")
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(["codex.resetWatch"], forKey: Self.disabledKey)

        SettingsSchema.restoreLegacyHiddenResetWatch(defaults)

        XCTAssertEqual(defaults.stringArray(forKey: Self.disabledKey), ["codex.resetWatch"])
    }

    func testV4KeepsResetWatchHiddenWhenLegacyListIsUnreadable() {
        let (defaults, domain) = makeDefaults("V4Unreadable")
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(Data("not json".utf8), forKey: Self.placedKey)
        defaults.set(["codex.resetWatch"], forKey: Self.disabledKey)

        SettingsSchema.restoreLegacyHiddenResetWatch(defaults)

        XCTAssertEqual(defaults.stringArray(forKey: Self.disabledKey), ["codex.resetWatch"])
    }

    func testV4IsIdempotent() throws {
        let (defaults, domain) = makeDefaults("V4Idempotent")
        defer { defaults.removePersistentDomain(forName: domain) }
        try savePlaced(legacyCodexPlaced, in: defaults)
        defaults.set(["codex.resetWatch", "codex.spark"], forKey: Self.disabledKey)

        SettingsSchema.restoreLegacyHiddenResetWatch(defaults)
        SettingsSchema.restoreLegacyHiddenResetWatch(defaults)

        XCTAssertEqual(defaults.stringArray(forKey: Self.disabledKey), ["codex.spark"])
    }

    // MARK: - Helpers

    private static let placedKey = "openusage.layout.v1"
    private static let disabledKey = "openusage.layout.v1.disabledMetrics"

    private func saveLegacyLayout(in defaults: UserDefaults) throws {
        let placed = legacyCodexPlaced.map { PlacedWidget(descriptorID: $0) }
        defaults.set(try JSONEncoder().encode(placed), forKey: "layout")
        defaults.set(try JSONEncoder().encode(["codex": legacyCodexOrder]), forKey: "layout.metricOrderByProvider")
        XCTAssertNil(defaults.object(forKey: "layout.disabledMetrics"))
    }

    private func savePlaced(_ ids: [String], in defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(ids.map { PlacedWidget(descriptorID: $0) }), forKey: Self.placedKey)
    }

    private func makeDefaults(_ name: String) -> (UserDefaults, String) {
        let suite = "EgasuTests.CodexResetWatchVisibility.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }
}

extension WidgetRegistry {
    @MainActor
    fileprivate static var codexOnly: WidgetRegistry { .from([CodexProvider()]) }
}
