import XCTest

@testable import Egasu

@MainActor
final class LayoutPersistenceTests: XCTestCase {
    func testLoadsEveryExistingKeyAndFormat() throws {
        let defaults = makeDefaults("LoadsExistingKeys")
        defaults.set(try JSONEncoder().encode([PlacedWidget(descriptorID: "claude.session")]), forKey: "layout")
        defaults.set(try JSONEncoder().encode(["cursor", "claude"]), forKey: "layout.providerOrder")
        defaults.set(
            try JSONEncoder().encode(["claude": ["claude.weekly", "claude.session"]]),
            forKey: "layout.metricOrderByProvider"
        )
        defaults.set(try JSONEncoder().encode(["claude.session"]), forKey: "layout.seededDefaults")
        defaults.set(["claude.session"], forKey: "layout.menuBarPins")
        defaults.set(["claude.weekly"], forKey: "layout.expandedMetrics")
        defaults.set(["cursor.requests"], forKey: "layout.expandOnEnable")
        defaults.set(["claude"], forKey: "layout.expandedProviders")
        defaults.set(["claude.weekly"], forKey: "layout.priorityPins")

        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")

        XCTAssertTrue(persistence.hasStoredLayout)
        XCTAssertTrue(persistence.hasStoredSeededDefaults)
        XCTAssertEqual(persistence.loadPlaced()?.map(\.descriptorID), ["claude.session"])
        XCTAssertEqual(persistence.loadProviderOrder(), ["cursor", "claude"])
        XCTAssertEqual(persistence.loadMetricOrder()?["claude"], ["claude.weekly", "claude.session"])
        XCTAssertEqual(persistence.loadSeededDefaults(), ["claude.session"])
        XCTAssertEqual(persistence.loadPins(), ["claude.session"])
        XCTAssertEqual(persistence.loadExpandedMetrics(), ["claude.weekly"])
        XCTAssertEqual(persistence.loadExpandOnEnable(), ["cursor.requests"])
        XCTAssertTrue(persistence.hasOnDemandState)

        persistence.clearOnDemandState()
        XCTAssertFalse(persistence.hasOnDemandState, "On Demand 이전 뒤 캐럿 키 삭제")
        XCTAssertNil(defaults.object(forKey: "layout.expandedProviders"))
        XCTAssertEqual(persistence.loadPriorityPins(), ["claude.weekly"])
        XCTAssertTrue(persistence.hasStoredPriorityPins)
    }

    func testSavesEveryExistingKeyAndFormat() throws {
        let defaults = makeDefaults("SavesExistingKeys")
        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")

        persistence.savePlaced([PlacedWidget(descriptorID: "claude.session")])
        persistence.saveProviderOrder(["cursor", "claude"])
        persistence.saveMetricOrder(["claude": ["claude.weekly", "claude.session"]])
        persistence.saveSeededDefaults(["claude.session"])
        persistence.savePriorityPins(["claude.weekly"])

        XCTAssertEqual(
            try decode([PlacedWidget].self, key: "layout", defaults: defaults).map(\.descriptorID),
            ["claude.session"]
        )
        XCTAssertEqual(
            try decode([String].self, key: "layout.providerOrder", defaults: defaults),
            ["cursor", "claude"]
        )
        XCTAssertEqual(
            try decode([String: [String]].self, key: "layout.metricOrderByProvider", defaults: defaults)["claude"],
            ["claude.weekly", "claude.session"]
        )
        XCTAssertEqual(try decode([String].self, key: "layout.seededDefaults", defaults: defaults), ["claude.session"])
        XCTAssertEqual(Set(defaults.stringArray(forKey: "layout.priorityPins") ?? []), ["claude.weekly"])
    }

    func testAccountSwitchPreservesMetricOrderForProviderWithoutProfileMapping() {
        let defaults = makeDefaults("UnmappedProviderOrder")
        let persistence = LayoutPersistence(defaults: defaults, storageKey: "layout")
        persistence.saveDisabledMetrics([])
        persistence.reconcileAccountProfiles(["codex": "personal"], registry: .mock)
        let claudeOrder = [
            "claude.session", "claude.trend", "claude.weekly", "claude.today", "claude.extra",
        ]
        persistence.saveMetricOrder(["claude": claudeOrder])

        XCTAssertTrue(persistence.reconcileAccountProfiles(["codex": "work"], registry: .mock))

        XCTAssertEqual(persistence.loadMetricOrder()?["claude"], claudeOrder)
    }

    private func decode<T: Decodable>(_ type: T.Type, key: String, defaults: UserDefaults) throws -> T {
        let data = try XCTUnwrap(defaults.data(forKey: key))
        return try JSONDecoder().decode(type, from: data)
    }

    private func makeDefaults(_ name: String) -> UserDefaults {
        let suite = "EgasuTests.LayoutPersistence.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }
}
