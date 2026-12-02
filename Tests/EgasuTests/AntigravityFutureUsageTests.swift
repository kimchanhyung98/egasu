import Foundation
import XCTest

@testable import Egasu

@MainActor
final class AntigravityFutureUsageTests: XCTestCase {
    func testFutureRecordsRemainCachedUntilTheirTimestamp() async throws {
        let now = try XCTUnwrap(
            Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 12))
        )
        let db = try AntigravityScannerDatabase()
        defer { db.remove() }
        try db.model(index: 0, name: "future-test-model")
        try db.step(index: 1, date: now.addingTimeInterval(-60), input: 10, output: 0)
        try db.step(index: 2, date: now, input: 20, output: 0)
        try db.step(index: 3, date: now.addingTimeInterval(60), input: 40, output: 0)
        try db.step(index: 4, date: now.addingTimeInterval(86_400), input: 80, output: 0)
        let original = try Data(contentsOf: URL(fileURLWithPath: db.path))
        let scanner = AntigravityUsageScanner(databasePaths: { [db.path] })
        let pricing = ModelPricing(
            supplement: PricingSupplement(),
            primary: PricingCatalog(entries: [
                "future-test-model": ModelRates(
                    inputPerMillion: 1,
                    outputPerMillion: 1,
                    cacheWritePerMillion: 1,
                    cacheReadPerMillion: 1
                )
            ]),
            secondary: PricingCatalog()
        )

        for (offset, tokens) in [(0.0, 30), (60.0, 70), (86_400.0, 150)] {
            let result = try await scanner.scan(now: now.addingTimeInterval(offset), pricing: pricing)
            let scan = try XCTUnwrap(result)
            XCTAssertEqual(scan.series.daily.reduce(0) { $0 + $1.totalTokens }, tokens)
            XCTAssertEqual(
                scan.series.daily.compactMap(\.costUSD).reduce(0, +),
                Double(tokens) / 1_000_000,
                accuracy: 1e-12
            )
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: db.path)), original)
        }
    }
}
