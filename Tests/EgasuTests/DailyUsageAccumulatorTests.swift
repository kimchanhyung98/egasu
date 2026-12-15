import XCTest

@testable import Egasu

final class DailyUsageAccumulatorTests: XCTestCase {
    func testDayKeyUsesInjectedCalendarAndZeroPads() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // 2024-03-07 23:30 UTC — month·day 두 자리 zero pad 확인
        let date = calendar.date(from: DateComponents(year: 2024, month: 3, day: 7, hour: 23, minute: 30))!
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: date, calendar: calendar), "2024-03-07")

        // key는 local-calendar 기준 — 동일 시점이 time zone에 따라 다른 날짜
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        XCTAssertEqual(DailyUsageAccumulator.dayKey(from: date, calendar: tokyo), "2024-03-08")
    }

    func testDayKeyMatchesFormatSpecifierOutputAcrossCalendars() {
        // `Calendar.current`는 사용자 설정에 따라 그레고리력이 아닐 수 있음 — 작은 연도도 기존 `%04d` 결과 유지.
        let identifiers: [Calendar.Identifier] = [.gregorian, .japanese, .buddhist, .hebrew, .islamicCivil, .chinese]
        var generator = LogTestRandomGenerator(seed: 0xDA7E)
        for identifier in identifiers {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
            for _ in 0..<200 {
                let seconds = Int.random(in: 0..<4_102_444_800, using: &generator)  // 1970 ..< 2100
                let date = Date(timeIntervalSince1970: TimeInterval(seconds))
                let components = calendar.dateComponents([.year, .month, .day], from: date)
                let expected = String(
                    format: "%04d-%02d-%02d",
                    components.year ?? 0,
                    components.month ?? 0,
                    components.day ?? 0
                )
                XCTAssertEqual(DailyUsageAccumulator.dayKey(from: date, calendar: calendar), expected, "\(identifier)")
            }
        }
    }

    func testDayKeyCacheMatchesDayKeyAcrossDSTAndPartialHourOffsets() throws {
        // 2026년 3–4월·9–11월 — 미국·칠레(자정 전환)·로드하우(30분 전환) DST와 +5:30·+5:45 시간대 포함.
        let zones = ["America/New_York", "America/Santiago", "Australia/Lord_Howe", "Asia/Kolkata", "Asia/Kathmandu"]
        let ranges: [(start: TimeInterval, end: TimeInterval)] = [
            (1_772_323_200, 1_776_211_200),  // 2026-03-01 ..< 2026-04-15 UTC
            (1_788_220_800, 1_794_268_800),  // 2026-09-01 ..< 2026-11-10 UTC
        ]
        for identifier in zones {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: identifier))
            var dates: [Date] = []
            for range in ranges {
                // 17분 간격 순회와 하루 경계 직전·직후 시각.
                dates += stride(from: range.start, to: range.end, by: 17 * 60).map { Date(timeIntervalSince1970: $0) }
                var day = try XCTUnwrap(calendar.dateInterval(of: .day, for: Date(timeIntervalSince1970: range.start)))
                while day.start.timeIntervalSince1970 < range.end {
                    dates += [day.start, day.start.addingTimeInterval(0.001), day.end.addingTimeInterval(-0.001)]
                    day = try XCTUnwrap(calendar.dateInterval(of: .day, for: day.end))
                }
            }
            // 시간순·무작위 순서 모두 확인 — 캐시 적중과 교체가 섞이는 순서.
            var generator = LogTestRandomGenerator(seed: 0xD57)
            for ordered in [dates.sorted(), dates.shuffled(using: &generator)] {
                var cache = DailyUsageAccumulator.DayKeyCache(calendar: calendar)
                for date in ordered {
                    XCTAssertEqual(
                        cache.key(for: date),
                        DailyUsageAccumulator.dayKey(from: date, calendar: calendar),
                        "\(identifier) \(date)"
                    )
                }
            }
        }
    }

    func testBuildSortsDaysNewestFirstAndSumsPerModel() {
        var accumulator = DailyUsageAccumulator()
        accumulator.add(day: "2024-06-01", tokens: 100, cost: 1.0, model: "sonnet")
        accumulator.add(day: "2024-06-03", tokens: 50, cost: 0.5, model: "sonnet")
        accumulator.add(day: "2024-06-01", tokens: 200, cost: 2.0, model: "sonnet")
        accumulator.add(day: "2024-06-01", tokens: 10, cost: 0.1, model: "opus")

        let scan = accumulator.build()
        XCTAssertEqual(scan.series.daily.map(\.date), ["2024-06-03", "2024-06-01"])
        XCTAssertEqual(scan.series.daily.map(\.totalTokens), [50, 310])
        // 집계된 날은 항상 가격 산정 — 생략에 의한 nil 금지
        XCTAssertEqual(scan.series.daily[1].costUSD ?? -1, 3.1, accuracy: 0.0001)

        let june1 = scan.modelUsage?.daily.first { $0.date == "2024-06-01" }
        let models = Dictionary(uniqueKeysWithValues: (june1?.models ?? []).map { ($0.model, $0) })
        XCTAssertEqual(models["sonnet"]?.totalTokens, 300)
        XCTAssertEqual(models["sonnet"]?.costUSD ?? -1, 3.0, accuracy: 0.0001)
        XCTAssertEqual(models["opus"]?.totalTokens, 10)
    }

    func testModelCaseDifferencesMergeBeforeCloudValidation() throws {
        let day = "2026-12-01"
        var native = DailyUsageAccumulator()
        native.add(day: day, tokens: 10, cost: 1, model: "GLM-5.2")
        var shared = DailyUsageAccumulator()
        shared.add(day: day, tokens: 25, cost: 2, model: "glm-5.2")
        let history = try XCTUnwrap(DailyUsageAccumulator.merged([native.build(), shared.build()])?.usageHistory)
        let document = UsageHistoryDocument(
            deviceID: "mac",
            deviceName: "Mac",
            updatedAt: Date(),
            providers: ["claude": history]
        )
        try document.validate()
        let models = try XCTUnwrap(history.modelUsage?.daily.first?.models)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models.first?.model, "glm-5.2")
        XCTAssertEqual(models.first?.totalTokens, 35)
        XCTAssertEqual(models.first?.costUSD, 3)
    }

    func testUnknownModelMetadataAloneDoesNotCreateUsage() {
        var accumulator = DailyUsageAccumulator()
        accumulator.addUnknownModel(day: "2024-06-02", model: "mystery-model")

        let scan = accumulator.build()
        // 모델 이름만 추가해도 토큰·비용 이력을 만들지 않음.
        XCTAssertTrue(scan.series.daily.isEmpty)
        XCTAssertEqual(scan.modelUsage?.daily.isEmpty, true)
        XCTAssertEqual(scan.unknownModelsByDay, ["2024-06-02": ["mystery-model"]])
    }

    func testMergedMetadataFailuresCannotBecomeAuthoritativeEmptyHistory() throws {
        let invalid = LogUsageScan(
            series: DailyUsageSeries(daily: []),
            unknownModelsByDay: [:],
            rejectedMetadataRows: 1
        )
        let merged = try XCTUnwrap(DailyUsageAccumulator.merged([invalid, nil]))
        XCTAssertEqual(merged.rejectedMetadataRows, 1)
        XCTAssertNotNil(merged.metadataWarning)
        XCTAssertNil(merged.numericWarning)
        XCTAssertNil(merged.usageHistory)
    }

    func testUnpricedTokensKeepCostIncompleteAcrossNativeAndICloudMerges() throws {
        let now = Date()
        let day = DailyUsageAccumulator.dayKey(from: now)
        var native = DailyUsageAccumulator()
        native.add(day: day, tokens: 100, cost: 1, model: "priced")
        var shared = DailyUsageAccumulator()
        shared.add(day: day, tokens: 50, cost: nil, model: "unpriced")
        let merged = try XCTUnwrap(DailyUsageAccumulator.merged([native.build(), shared.build()]))
        XCTAssertEqual(merged.series.daily.first?.totalTokens, 150)
        XCTAssertNil(merged.series.daily.first?.costUSD)
        XCTAssertEqual(merged.modelUsage?.daily.first?.models.first { $0.model == "priced" }?.costUSD, 1)
        let synced = UsageHistoryAggregator.mergeHistories(
            [
                try XCTUnwrap(native.build().usageHistory), try XCTUnwrap(shared.build().usageHistory),
            ],
            now: now
        )
        XCTAssertEqual(synced.series, merged.series)
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            merged.series,
            to: &lines,
            now: now,
            modelUsage: merged.modelUsage,
            modelSourceNote: "Fixture source"
        )
        XCTAssertEqual(lines.count, 2)
        for line in lines {
            guard case .values(_, let values, _, _, _, let breakdown) = line else {
                return XCTFail("Expected values line")
            }
            XCTAssertFalse(values.contains { $0.kind == .dollars })
            XCTAssertEqual(values.first { $0.kind == .count }?.number, 150)
            XCTAssertNil(breakdown?.totalCostUSD)
            XCTAssertEqual(breakdown?.models.first { $0.model == "priced" }?.costUSD, 1)
        }
    }

    func testZeroTokenUnknownCostDoesNotHidePricedUsageButReportedCostIsKept() {
        var accumulator = DailyUsageAccumulator()
        accumulator.add(day: "2026-11-01", tokens: 100, cost: 1, model: "priced")
        accumulator.add(day: "2026-11-01", tokens: 0, cost: nil, model: "unknown")

        let before = accumulator.build()
        XCTAssertEqual(before.series.daily, [DailyUsageEntry(date: "2026-11-01", totalTokens: 100, costUSD: 1)])
        XCTAssertFalse(before.modelUsage?.daily.first?.models.contains(where: { $0.model == "unknown" }) == true)

        accumulator.add(day: "2026-11-01", tokens: 0, cost: 0.25, model: "reported-cost")
        let after = accumulator.build()
        XCTAssertEqual(after.series.daily, [DailyUsageEntry(date: "2026-11-01", totalTokens: 100, costUSD: 1.25)])
        XCTAssertEqual(after.modelUsage?.daily.first?.models.first { $0.model == "reported-cost" }?.costUSD, 0.25)
    }

    func testUnpricedDayDoesNotBecomePartialThirtyDayCost() {
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            .init(daily: [
                .init(date: "2026-11-01", totalTokens: 100, costUSD: 1),
                .init(date: "2026-11-02", totalTokens: 50, costUSD: nil),
            ]),
            to: &lines
        )
        guard case .values(_, let values, _, _, _, _) = lines.first(where: { $0.label == "Last 30 Days" }) else {
            return XCTFail("Expected token-only period total")
        }
        XCTAssertEqual(values.map(\.kind), [.count])
        XCTAssertEqual(values.first?.number, 150)
    }

    func testMergeRetainsSeriesWhenSourceHasNoModelBreakdown() throws {
        let scan = LogUsageScan(
            series: .init(daily: [.init(date: "2026-11-01", totalTokens: 100, costUSD: nil)]),
            unknownModelsByDay: [:]
        )
        let merged = try XCTUnwrap(DailyUsageAccumulator.merged([scan]))
        XCTAssertEqual(merged.series, scan.series)
        XCTAssertEqual(merged.modelUsage?.daily.first?.models.first?.model, ModelUsageEntry.unattributedModelName)
    }
}
