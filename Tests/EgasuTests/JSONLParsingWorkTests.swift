import Darwin
import XCTest

@testable import Egasu

final class JSONLParsingWorkTests: XCTestCase {
    func testLineIterationMatchesSplitForBoundariesAndDataSlices() {
        let inputs = [
            Data(), Data([0x0A]), Data("\n\n".utf8), Data("first".utf8),
            Data("\nfirst\n\nlast".utf8), Data("first\r\nlast\r\n".utf8),
            Data(#"{"text":"escaped\nnewline"}"#.utf8),
            Data([0xFF, 0x0A, 0x00, 0xFE, 0x0A]), Data("한국어\n日本語\n".utf8),
        ]
        for input in inputs {
            XCTAssertEqual(Array(JSONLScanning.lines(in: input)), input.split(separator: 0x0A))
            var padded = Data([0xAA])
            padded.append(input)
            padded.append(0xBB)
            let slice = padded[1..<(padded.count - 1)]
            XCTAssertEqual(Array(JSONLScanning.lines(in: slice)), slice.split(separator: 0x0A))
        }
    }

    func testLineIterationMatchesSplitForDeterministicMixedBytes() {
        var seed: UInt64 = 0xB10C
        for length in 0..<128 {
            var bytes: [UInt8] = []
            for _ in 0..<length {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                bytes.append(seed % 4 == 0 ? 0x0A : UInt8(truncatingIfNeeded: seed >> 32))
            }
            let input = Data(bytes)
            let lines = JSONLScanning.lines(in: input)
            XCTAssertEqual(Array(lines), input.split(separator: 0x0A))
            var padded = Data([0xAA])
            padded.append(input)
            padded.append(0xBB)
            let slice = padded[1..<(padded.count - 1)]
            XCTAssertEqual(slice.startIndex, 1)
            XCTAssertEqual(Array(JSONLScanning.lines(in: slice)), slice.split(separator: 0x0A))
        }
    }

    func testLineSequenceKeepsIteratorsIndependent() {
        let expected = [Data("first".utf8), Data("second".utf8)]
        let lines = JSONLScanning.lines(in: Data("first\nsecond\n".utf8))
        var first = lines.makeIterator()
        var second = lines.makeIterator()

        XCTAssertEqual(first.next(), expected[0])
        XCTAssertEqual(first.next(), expected[1])
        XCTAssertNil(first.next())
        XCTAssertEqual(second.next(), expected[0])
        XCTAssertEqual(second.next(), expected[1])
        XCTAssertNil(second.next())
        XCTAssertEqual(Array(lines), expected)
    }

    func testFileLineReaderMatchesInMemoryLinesAcrossBlockBoundaries() throws {
        var inputs = [
            Data(), Data([0x0A]), Data("\n\n".utf8), Data("first".utf8),
            Data("\nfirst\n\nlast".utf8), Data("first\r\nlast\r\n".utf8),
            Data([0xFF, 0x0A, 0x00, 0xFE, 0x0A]), Data("한국어\n日本語\n".utf8),
        ]
        var seed: UInt64 = 0xF11E
        for length in stride(from: 1, to: 200, by: 7) {
            var bytes: [UInt8] = []
            for _ in 0..<length {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                bytes.append(seed % 5 == 0 ? 0x0A : UInt8(truncatingIfNeeded: seed >> 32))
            }
            inputs.append(Data(bytes))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("egasu-lines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        for input in inputs {
            try input.write(to: url)
            let expected = Array(JSONLScanning.lines(in: input))
            for blockSize in [1, 2, 3, 5, 8, 64, 8 * 1024 * 1024] {
                var actual: [Data] = []
                try JSONLScanning.forEachLine(inFileAt: url.path, blockSize: blockSize) { actual.append($0) }
                XCTAssertEqual(actual, expected, "blockSize=\(blockSize)")
            }
        }
    }

    func testFileLineReaderThrowsWhenFileCannotBeRead() {
        let directory = FileManager.default.temporaryDirectory
        let missing = directory.appendingPathComponent("egasu-missing-\(UUID().uuidString)")
        XCTAssertThrowsError(try JSONLScanning.forEachLine(inFileAt: missing.path) { _ in })
        XCTAssertThrowsError(try JSONLScanning.forEachLine(inFileAt: directory.path) { _ in })
        XCTAssertThrowsError(try JSONLScanning.contents(atPath: missing.path))
    }

    func testTypeMarkersMatchSeparateMarkerSearch() {
        let names = ["token_count", "turn_context", "compacted"]
        let markers = JSONLScanning.TypeMarkers(names)
        let fragments = [
            #""type":""#, "token_count", "turn_context", "compacted", #"""#, #""type":"token_count""#,
            #""type": "token_count""#, "token_counts", #"\""#, "x", ":", "type", "{", "}",
        ]
        var lines = [
            #"{"type":"event_msg","payload":{"type":"token_count"}}"#,
            #"{"type":"type":"token_count"}"#,
            #"{"type":"turn_context"#,
            #"{"type":"token_counts"}"#,
            #"{"type": "token_count"}"#,
            #"{"type":"response_item","payload":{"type":"message"}}"#,
            #""type":"compacted""#,
            "",
        ]
        var seed: UInt64 = 0x7E57
        for _ in 0..<2_000 {
            var line = ""
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            for _ in 0..<(seed >> 60) {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                line += fragments[Int(seed >> 33) % fragments.count]
            }
            lines.append(line)
        }
        for line in lines {
            var padded = Data([0xAA])
            padded.append(Data(line.utf8))
            padded.append(0xBB)
            for data in [Data(line.utf8), padded[1..<(padded.count - 1)]] {
                let expected = names.contains { data.range(of: Data(("\"type\":\"" + $0 + "\"").utf8)) != nil }
                XCTAssertEqual(markers.matches(data), expected, line)
            }
        }
    }

    func testCodexFileParsingMatchesInMemoryParsing() throws {
        let row = "{\"type\":\"response_item\",\"payload\":\"" + String(repeating: "x", count: 1_024) + "\"}\n"
        let lines = [
            CodexLogFixture.turnContext(timestamp: "2026-05-12T08:00:00.000Z", model: "gpt-5.2"),
            CodexLogFixture.threadSettingsApplied(timestamp: "2026-05-12T08:00:00.000Z", serviceTier: "fast"),
            CodexLogFixture.tokenCount(
                timestamp: "2026-05-12T08:01:00.000Z",
                totals: CodexLogFixture.usage(input: 100, output: 20)
            ),
            CodexLogFixture.tokenCount(
                timestamp: "2026-05-12T08:02:00.000Z",
                totals: CodexLogFixture.usage(input: 150, output: 30)
            ),
        ]
        let input = Data((lines.joined(separator: "\n" + row) + "\n" + row).utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("egasu-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try input.write(to: url)
        let expected = CodexLogUsageScanner.parseFile(input)
        XCTAssertEqual(expected.map(\.input), [100, 50])
        XCTAssertTrue(expected.allSatisfy(\.isFast))
        XCTAssertEqual(try CodexLogUsageScanner.parseFile(atPath: url.path), expected)
        XCTAssertThrowsError(try CodexLogUsageScanner.parseFile(atPath: url.path + ".missing"))
    }

    func testCodexRetainsModelTierAndTotalsAcrossUnusedRows() {
        let timestamp = "2026-05-12T08:00:00.000Z"
        let lines = [
            CodexLogFixture.turnContext(timestamp: timestamp, model: "gpt-5.2"),
            CodexLogFixture.threadSettingsApplied(timestamp: timestamp, serviceTier: "fast"),
            CodexLogFixture.tokenCount(
                timestamp: "2026-05-12T08:01:00.000Z",
                totals: CodexLogFixture.usage(input: 100, output: 20)
            ),
            CodexLogFixture.turnContext(timestamp: timestamp, model: "gpt-5.4"),
            CodexLogFixture.tokenCount(
                timestamp: "2026-05-12T08:02:00.000Z",
                totals: CodexLogFixture.usage(input: 150, output: 30)
            ),
        ]
        let expected = CodexLogUsageScanner.parseFile(Data(lines.joined(separator: "\n").utf8))
        XCTAssertEqual(expected.map(\.input), [100, 50])
        XCTAssertEqual(expected.map(\.model), ["gpt-5.2", "gpt-5.4"])
        XCTAssertTrue(expected.allSatisfy(\.isFast))
        check(provider: "codex", lines: lines, expected: expected, parse: CodexLogUsageScanner.parseFile)
    }

    func testClaudeRetainsUsageAcrossUnusedRows() {
        let lines = [
            ClaudeLogFixture.usageLine(
                timestamp: "2026-05-12T08:00:00.000Z",
                input: 100,
                output: 20,
                speed: "fast"
            )
        ]
        let expected = ClaudeLogUsageScanner.parseFile(Data(lines[0].utf8))
        XCTAssertEqual(expected.count, 1)
        check(provider: "claude", lines: lines, expected: expected, parse: ClaudeLogUsageScanner.parseFile)
    }

    func testPiRetainsUsageAcrossUnusedRows() throws {
        let lines = [
            #"{"type":"message","timestamp":"2026-05-12T08:00:00.000Z","message":{"role":"assistant","provider":"openai-codex","model":"gpt-5.2","usage":{"input":100,"output":20,"totalTokens":120}}}"#
        ]
        let expected = try UsageRecordFixture.piRecords(Data(lines[0].utf8))
        XCTAssertEqual(expected.count, 1)
        try check(provider: "pi", lines: lines, expected: expected, parse: UsageRecordFixture.piRecords)
    }

    private func check<Item: Equatable>(
        provider: String,
        lines: [String],
        expected: [Item],
        parse: (Data) throws -> [Item]
    ) rethrows {
        let benchmarking = ProcessInfo.processInfo.environment["EGASU_JSONL_BENCHMARK"] == "1"
        let row = "{\"type\":\"response_item\",\"payload\":\"" + String(repeating: "x", count: 1_024) + "\"}\r\n"
        let noise = String(repeating: row, count: benchmarking ? 8_192 : 32)
        let input = Data(("\n" + noise + lines.joined(separator: "\r\n\n" + noise)).utf8)
        for run in 0..<(benchmarking ? 3 : 1) {
            let wallStart = Date()
            let cpuStart = clock()
            let actual = try parse(input)
            let cpuSeconds = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
            let wallSeconds = Date().timeIntervalSince(wallStart)
            XCTAssertEqual(actual, expected)
            if benchmarking {
                print(
                    "JSONL_BENCH provider=\(provider) run=\(run) bytes=\(input.count) cpu=\(cpuSeconds) wall=\(wallSeconds)"
                )
            }
        }
    }
}
