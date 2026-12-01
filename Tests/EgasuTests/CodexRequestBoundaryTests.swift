import XCTest

@testable import Egasu

final class CodexRequestBoundaryTests: XCTestCase {
    private let previousDay = "2026-11-01T12:00:00Z"
    private let currentDay = "2026-11-02T12:00:00Z"

    func testLegacyDeltaContainingTwoShortRequestsUsesBaseRatesOnItsOwnDay() throws {
        let lines =
            context() + [
                count(last: 100_000, total: 100_000, at: previousDay),
                count(last: 150_000, total: 400_000),
            ]
        let events = parse(lines)
        XCTAssertEqual(events.map(\.input), [100_000, 300_000])
        XCTAssertEqual(events.map(\.granularity), [.request, .aggregate])
        for ordered in [events + parse(lines), Array((events + parse(lines)).reversed())] {
            let scan = aggregate(ordered)
            XCTAssertEqual(scan.series.daily.map(\.totalTokens), [300_000, 100_000])
            XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), 6, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(scan.series.daily.last?.costUSD), 2, accuracy: 1e-9)
            XCTAssertEqual(scan.modelUsage?.daily.first?.models.first?.totalTokens, 300_000)
        }
    }

    func testMatchingLastUsageKeepsTheCyberLongContextBoundary() throws {
        for (input, expected) in [(272_000, 6.44), (272_001, 12.38004)] {
            let events = parse(
                context() + [
                    count(last: 100_000, total: 100_000, at: previousDay),
                    count(last: input, total: 100_000 + input, output: 10_000),
                ]
            )
            XCTAssertEqual(events.map(\.granularity), [.request, .request])
            let scan = aggregate(events)
            XCTAssertEqual(scan.series.daily.first?.totalTokens, input + 10_000)
            XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), expected, accuracy: 1e-9)
        }
    }

    func testLastOnlyAndTotalsOnlyUsageKeepDifferentRequestBoundaries() throws {
        let usage = CodexLogFixture.usage(input: 272_001, output: 10_000)
        let request = parse(context() + [CodexLogFixture.tokenCount(timestamp: currentDay, last: usage)])
        let cumulative = parse(context() + [CodexLogFixture.tokenCount(timestamp: currentDay, totals: usage)])
        XCTAssertEqual(request.first?.granularity, .request)
        XCTAssertEqual(cumulative.first?.granularity, .aggregate)
        try assertUsage(request, tokens: 282_001, cost: 12.38004)
        try assertUsage(cumulative, tokens: 282_001, cost: 6.44002)
    }

    func testLedgerRequestReplacesItsLegacyCopiesAndKeepsLongContextRates() throws {
        let baseline = context() + [count(last: 100_000, total: 100_000, at: previousDay)]
        let legacy = count(last: 272_001, total: 372_001, output: 10_000)
        let older = parse(baseline + [legacy])
        for lines in [
            [record(input: 272_001, output: 10_000), legacy],
            [legacy, record(input: 272_001, output: 10_000)],
        ] {
            let newer = parse(baseline + lines)
            XCTAssertEqual(newer.map(\.granularity), [.request, .request])
            XCTAssertEqual(newer.last?.usageRecordID, "session:response")
            for events in [older + newer, newer + older] {
                try assertUsage(events, tokens: 382_001, cost: 14.38004)
                let scan = aggregate(events)
                XCTAssertEqual(scan.series.daily.map(\.totalTokens), [282_001, 100_000])
                XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), 12.38004, accuracy: 1e-9)
            }
        }
    }

    func testPartiallyReconciledResidualDoesNotKeepTheOriginalRequestBoundary() throws {
        let baseline = context() + [count(last: 100_000, total: 100_000, at: previousDay)]
        let legacy = count(last: 400_000, total: 500_000)
        let older = parse(baseline + [legacy])
        let newer = parse(baseline + [record(input: 100_000), legacy])
        XCTAssertEqual(newer.map(\.input), [100_000, 100_000, 300_000])
        XCTAssertEqual(newer.map(\.granularity), [.request, .request, .aggregate])
        for events in [older + newer, newer + older] {
            try assertUsage(events, tokens: 500_000, cost: 10)
            let scan = aggregate(events)
            XCTAssertEqual(scan.series.daily.map(\.totalTokens), [400_000, 100_000])
            XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), 8, accuracy: 1e-9)
        }
    }

    func testFreshUnconsumedLastUsageRestoresTheResidualRequestBoundary() throws {
        let baseline = context() + [count(last: 100_000, total: 100_000, at: previousDay)]
        let legacy = count(last: 300_000, total: 510_000)
        let older = parse(baseline + [legacy])
        let newer = parse(baseline + [record(input: 110_000), legacy])
        XCTAssertEqual(newer.map(\.input), [100_000, 110_000, 300_000])
        XCTAssertEqual(newer.map(\.granularity), [.request, .request, .request])
        for events in [older + newer, newer + older] {
            try assertUsage(events, tokens: 510_000, cost: 16.2)
            XCTAssertEqual(try XCTUnwrap(aggregate(events).series.daily.first?.costUSD), 14.2, accuracy: 1e-9)
        }
    }

    func testLastUsageMatchingAConsumedRecordDoesNotConfirmTheResidualBoundary() throws {
        let events = parse(
            context() + [
                count(last: 100_000, total: 100_000, at: previousDay),
                record(input: 300_000), count(last: 300_000, total: 700_000),
            ]
        )
        XCTAssertEqual(events.map(\.input), [100_000, 300_000, 300_000])
        XCTAssertEqual(events.map(\.granularity), [.request, .request, .aggregate])
        try assertUsage(events, tokens: 700_000, cost: 20)
        XCTAssertEqual(try XCTUnwrap(aggregate(events).series.daily.first?.costUSD), 18, accuracy: 1e-9)
    }

    func testUnchangedLastUsageDoesNotConfirmTheResidualBoundary() throws {
        let events = parse(
            context() + [
                count(last: 300_000, total: 300_000, at: previousDay),
                record(input: 110_000), count(last: 300_000, total: 710_000),
            ]
        )
        XCTAssertEqual(events.last?.granularity, .aggregate)
        try assertUsage(events, tokens: 710_000, cost: 20.2)
        XCTAssertEqual(try XCTUnwrap(aggregate(events).series.daily.first?.costUSD), 8.2, accuracy: 1e-9)
    }

    func testExistingLongContextModelAlsoRequiresAConfirmedRequestBoundary() throws {
        for (last, expected) in [(150_000, 2.4), (300_000, 4.8)] {
            let events = parse(
                context(model: "gpt-6.2-astra") + [
                    count(last: 100_000, total: 100_000, at: previousDay), count(last: last, total: 400_000),
                ]
            )
            XCTAssertEqual(events.last?.granularity, last == 300_000 ? .request : .aggregate)
            let scan = aggregate(events)
            XCTAssertEqual(scan.series.daily.first?.totalTokens, 300_000)
            XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), expected, accuracy: 1e-9)
        }
    }

    func testValidRequestEvidenceWinsForTheSameSnapshotInEitherOrder() throws {
        let usage = CodexLogFixture.usage(input: 300_000, output: 0)
        let request = parse(context() + [count(last: 300_000, total: 300_000)])
        let cumulative = parse(context() + [CodexLogFixture.tokenCount(timestamp: currentDay, totals: usage)])
        for events in [request + cumulative, cumulative + request] {
            try assertUsage(events, tokens: 300_000, cost: 12)
        }
        for invalidNumericValues in [false, true] {
            var invalid = try XCTUnwrap(request.first)
            invalid.invalidNumericValues = invalidNumericValues
            invalid.invalidMetadata = !invalidNumericValues
            for events in [[invalid] + cumulative, cumulative + [invalid]] {
                try assertUsage(events, tokens: 300_000, cost: 6)
            }
        }
    }

    func testRequestEvidenceDoesNotCrossSessionIdentities() throws {
        let usage = CodexLogFixture.usage(input: 300_000, output: 0)
        let request = parse(context(session: "request-session") + [count(last: 300_000, total: 300_000)])
        let cumulative = parse(
            context(session: "aggregate-session") + [
                CodexLogFixture.tokenCount(timestamp: currentDay, totals: usage)
            ]
        )
        for events in [request + cumulative, cumulative + request] {
            try assertUsage(events, tokens: 600_000, cost: 18)
        }
    }

    func testUnreconciledDuplicateRequestEvidenceDoesNotDependOnOrder() throws {
        var request = try XCTUnwrap(parse(context() + [count(last: 300_000, total: 300_000)]).first)
        request.reconciliation = nil
        var cumulative = request
        cumulative.granularity = .aggregate
        for events in [[request, cumulative], [cumulative, request]] {
            try assertUsage(events, tokens: 300_000, cost: 12)
        }
    }

    func testVersionTwentyTwoCacheReparsesAndPersistsRequestBoundaries() async throws {
        let lines =
            context() + [
                count(last: 100_000, total: 100_000, at: previousDay), count(last: 150_000, total: 400_000),
            ]
        let home = try CodexLogFixture.makeHome(files: ["sessions/requests.jsonl": lines.joined(separator: "\n")])
        defer { try? FileManager.default.removeItem(at: home) }
        let files = JSONLScanning.jsonlFiles(under: home.appendingPathComponent("sessions"))
        let directory = home.appendingPathComponent("cache")
        let stale = parse(lines).map { event in
            var event = event
            event.granularity = .request
            return event
        }
        let old = IncrementalJSONLScanner<CodexLogUsageScanner.Event>(
            persistence: .init(
                namespace: "codex",
                schemaVersion: 22,
                directory: directory,
                writeDebounce: .milliseconds(1)
            )
        )
        _ = await old.items(from: files, since: .distantPast, cacheIdentity: "fixture") { _ in stale }
        await old.waitForPendingWritesForTesting()

        let persistence = JSONLScanCachePersistence(
            namespace: "codex",
            schemaVersion: CodexLogUsageScanner.cacheSchemaVersion,
            directory: directory,
            writeDebounce: .milliseconds(1)
        )
        let rebuilt = IncrementalJSONLScanner<CodexLogUsageScanner.Event>(persistence: persistence)
        let reparsed = await rebuilt.items(from: files, since: .distantPast, cacheIdentity: "fixture") { data in
            CodexLogUsageScanner.parseFile(data)
        }
        let expected = try XCTUnwrap(reparsed)
        XCTAssertEqual(expected.map(\.granularity), [.request, .aggregate])
        try assertUsage(expected, tokens: 400_000, cost: 8)
        await rebuilt.waitForPendingWritesForTesting()

        let reloaded = IncrementalJSONLScanner<CodexLogUsageScanner.Event>(persistence: persistence)
        let cached = await reloaded.items(from: files, since: .distantPast, cacheIdentity: "fixture") { _ in
            XCTFail("Expected the persisted request boundaries")
            return []
        }
        XCTAssertEqual(cached, expected)
        try assertUsage(try XCTUnwrap(cached), tokens: 400_000, cost: 8)
    }

    private func assertUsage(
        _ events: [CodexLogUsageScanner.Event],
        tokens: Int,
        cost: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let scan = aggregate(events)
        XCTAssertEqual(scan.series.daily.reduce(0) { $0 + $1.totalTokens }, tokens, file: file, line: line)
        XCTAssertFalse(scan.series.daily.contains { $0.costUSD == nil }, file: file, line: line)
        XCTAssertEqual(
            scan.series.daily.reduce(0) { $0 + ($1.costUSD ?? 0) },
            cost,
            accuracy: 1e-9,
            file: file,
            line: line
        )
        XCTAssertTrue(scan.unknownModelsByDay.isEmpty, file: file, line: line)
    }

    private func aggregate(_ events: [CodexLogUsageScanner.Event]) -> LogUsageScan {
        CodexLogUsageScanner.aggregate(events: events, since: .distantPast, pricing: TestPricing.bundled)
    }

    private func context(session: String = "session", model: String = "gpt-6-cyber") -> [String] {
        [
            line(type: "session_meta", payload: ["id": session]),
            line(type: "turn_context", payload: ["turn_id": "turn", "model": model]),
        ]
    }

    private func count(last: Int, total: Int, output: Int = 0, at: String? = nil) -> String {
        CodexLogFixture.tokenCount(
            timestamp: at ?? currentDay,
            last: CodexLogFixture.usage(input: last, output: output),
            totals: CodexLogFixture.usage(input: total, output: output)
        )
    }

    private func record(input: Int, output: Int = 0) -> String {
        line(
            type: "token_usage_record",
            payload: [
                "session_id": "session", "turn_id": "turn", "response_id": "response",
                "usage": CodexLogFixture.usage(input: input, output: output),
            ]
        )
    }

    private func line(type: String, payload: [String: Any]) -> String {
        String(
            decoding: try! JSONSerialization.data(withJSONObject: [
                "timestamp": currentDay, "type": type, "payload": payload,
            ]),
            as: UTF8.self
        )
    }

    private func parse(_ lines: [String]) -> [CodexLogUsageScanner.Event] {
        CodexLogUsageScanner.parseFile(Data(lines.joined(separator: "\n").utf8))
    }
}
