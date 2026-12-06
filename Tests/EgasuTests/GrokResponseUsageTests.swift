import XCTest

@testable import Egasu

final class GrokResponseUsageTests: XCTestCase {
    func testResponsesOutputAlreadyIncludesReasoning() {
        for (input, cached, output, reasoning, tokens, cost) in [
            (131, 128, 624, 246, 755, 0.003814),
            (6_003, 1_984, 711, 388, 6_714, 0.013296),
        ] {
            let scan = parse([
                applied(backend: "Responses"),
                usage(input: input, cached: cached, output: output, reasoning: reasoning),
            ])
            assertUsage(scan, tokens: tokens, cost: cost)
        }
    }

    func testChatCompletionsAndUnmarkedModelKeepSeparateReasoning() {
        for backend in [nil, "ChatCompletions"] as [String?] {
            assertUsage(parse([applied(backend: backend), usage()]), tokens: 1_001, cost: 0.005290)
        }
    }

    func testBackendChangesOnlyWithAppliedSessionModel() {
        let scan = parse([
            applied(backend: "Responses"), usage(),
            line("model changed", ctx: ["model": "grok-4.6", "api_backend": "ChatCompletions"]), usage(),
            applied(backend: "ChatCompletions"), usage(),
        ])
        assertUsage(scan, tokens: 2_511, cost: 0.012918)
    }

    func testExplicitSessionBackendSurvivesOtherSessionsAndProcessCatalog() {
        let scan = parse([
            applied(backend: "Responses", sid: "first"),
            applied(backend: "ChatCompletions", sid: "second"),
            line("model catalog: notifying clients", sid: nil, ctx: ["current_model_id": "grok-4.6"]),
            usage(sid: "first"), usage(sid: "second"), usage(sid: "first"),
        ])
        assertUsage(scan, tokens: 2_511, cost: 0.012918)
    }

    func testRestartAndUnmarkedModelApplicationClearOldBackend() {
        let suffixes = [
            [
                line("process resource limits", sid: nil, ctx: [:]),
                line("model catalog: notifying clients", sid: nil, ctx: ["current_model_id": "grok-4.6"]),
            ],
            [applied(backend: nil)],
        ]
        for suffix in suffixes {
            assertUsage(
                parse([applied(backend: "Responses"), usage()] + suffix + [usage()]),
                tokens: 1_756,
                cost: 0.009104
            )
        }
    }

    func testResponsesReasoningStillRequiresValidNumbers() {
        let scan = parse([applied(backend: "Responses"), usage(reasoning: -1), usage()])
        assertUsage(scan, tokens: 755, cost: 0.003814, rejected: 1)
        XCTAssertNotNil(scan.numericWarning)
    }

    func testLegacyLogWaitsForUsageTimestampAndKeepsModelAttribution() async throws {
        let now = try XCTUnwrap(
            Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12))
        )
        let nextDay = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
        let oldModelDate = JSONLScanning.sinceDate(daysBack: 30, now: now).addingTimeInterval(-60)
        let root = "/egasu-grok-future-usage-" + UUID().uuidString
        let path = root + "/logs/unified.jsonl"
        let log = """
            {"ts":"\(EgasuISO8601.string(from: oldModelDate))","pid":7,"msg":"model catalog: notifying clients","ctx":{"current_model_id":"grok-build"}}
            {"ts":"\(EgasuISO8601.string(from: now.addingTimeInterval(-60)))","pid":7,"sid":"legacy","msg":"shell.turn.inference_done","ctx":{"prompt_tokens":10}}
            {"ts":"\(EgasuISO8601.string(from: now))","pid":7,"sid":"legacy","msg":"shell.turn.inference_done","ctx":{"prompt_tokens":20}}
            {"ts":"\(EgasuISO8601.string(from: now.addingTimeInterval(30)))","pid":7,"sid":"legacy","msg":"backend_search: model switch","ctx":{"new_model":"grok-composer-2.5-fast","api_backend":"Responses"}}
            {"ts":"\(EgasuISO8601.string(from: now.addingTimeInterval(60)))","pid":7,"sid":"legacy","msg":"shell.turn.inference_done","ctx":{"prompt_tokens":40}}
            {"ts":"\(EgasuISO8601.string(from: nextDay))","pid":7,"sid":"legacy","msg":"shell.turn.inference_done","ctx":{"prompt_tokens":80}}
            """
        let files = FakeFiles([path: log])
        let scanner = GrokLogUsageScanner(
            files: files,
            environment: FakeEnvironment(["GROK_HOME": root]),
            homeDirectory: { URL(fileURLWithPath: root) }
        )
        let today = DailyUsageAccumulator.dayKey(from: now)
        let tomorrow = DailyUsageAccumulator.dayKey(from: nextDay)
        let cases: [(date: Date, tokens: Int, cost: Double, todayTokens: Int, switchedTokens: Int)] = [
            (now, 30, 0.00003, 30, 0),
            (now.addingTimeInterval(60), 70, 0.00015, 70, 40),
            (nextDay, 150, 0.00039, 70, 120),
        ]
        for scenario in cases {
            let scanned = await scanner.scan(now: scenario.date, pricing: TestPricing.bundled)
            let scan = try XCTUnwrap(scanned)
            assertUsage(scan, tokens: scenario.tokens, cost: scenario.cost)
            XCTAssertEqual(scan.series.daily.first { $0.date == today }?.totalTokens, scenario.todayTokens)
            XCTAssertEqual(
                scan.series.daily.first { $0.date == tomorrow }?.totalTokens,
                scenario.date == nextDay ? 80 : nil
            )
            let models = scan.modelUsage?.daily.flatMap(\.models) ?? []
            XCTAssertEqual(models.filter { $0.model == "grok-build" }.reduce(0) { $0 + $1.totalTokens }, 30)
            XCTAssertEqual(
                models.filter { $0.model == "grok-composer-2.5-fast" }.reduce(0) { $0 + $1.totalTokens },
                scenario.switchedTokens
            )
            XCTAssertEqual(files.files[path], log)
        }
    }

    private func assertUsage(
        _ scan: LogUsageScan,
        tokens: Int,
        cost: Double,
        rejected: Int = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(scan.series.daily.reduce(0) { $0 + $1.totalTokens }, tokens, file: file, line: line)
        XCTAssertEqual(
            scan.series.daily.compactMap(\.costUSD).reduce(0, +),
            cost,
            accuracy: 0.0000001,
            file: file,
            line: line
        )
        XCTAssertEqual(scan.rejectedNumericRows, rejected, file: file, line: line)
        XCTAssertEqual(scan.rejectedMetadataRows, 0, file: file, line: line)
    }

    private func applied(backend: String?, sid: String = "session") -> String {
        var ctx = ["new_model": "grok-4.6"]
        ctx["api_backend"] = backend
        return line("backend_search: model switch", sid: sid, ctx: ctx)
    }

    private func usage(
        input: Int = 131,
        cached: Int = 128,
        output: Int = 624,
        reasoning: Int = 246,
        sid: String = "session"
    ) -> String {
        line(
            "shell.turn.inference_done",
            sid: sid,
            ctx: [
                "prompt_tokens": input, "cached_prompt_tokens": cached,
                "completion_tokens": output, "reasoning_tokens": reasoning,
            ]
        )
    }

    private func line(_ message: String, sid: String? = "session", ctx: [String: Any]) -> String {
        var object: [String: Any] = ["ts": "2026-11-02T01:00:00Z", "pid": 7, "msg": message, "ctx": ctx]
        object["sid"] = sid
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func parse(_ lines: [String]) -> LogUsageScan {
        GrokLogUsageScanner.parse(lines.joined(separator: "\n"), since: .distantPast, pricing: TestPricing.bundled)
    }
}
