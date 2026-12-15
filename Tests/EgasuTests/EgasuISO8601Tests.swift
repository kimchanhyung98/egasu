import Foundation
import Testing

@testable import Egasu

struct EgasuISO8601Tests {
    @Test func parsesZuluISO() {
        let date = EgasuISO8601.date(from: "2099-01-01T00:00:00.000Z")
        #expect(date != nil)
    }

    @Test func normalizesMicrosecondsWithoutTimezoneLikeClaudeAPI() {
        let date = EgasuISO8601.date(from: "2099-01-01T00:00:00.123456")
        #expect(date != nil)
        #expect(EgasuISO8601.string(from: date!) == "2099-01-01T00:00:00.123Z")
    }

    @Test func normalizesSpaceSeparatedUTC() {
        let date = EgasuISO8601.date(from: "2099-01-01 00:00:00 UTC")
        #expect(date != nil)
    }

    /// `EgasuISO8601` 포매터 경로와 같은 설정 — 표준형 입력의 기준값.
    private static func makeReferenceFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    private static func expectBitIdentical(_ value: String, to formatter: ISO8601DateFormatter) {
        let expected = formatter.date(from: value)?.timeIntervalSinceReferenceDate.bitPattern
        let actual = EgasuISO8601.date(from: value)?.timeIntervalSinceReferenceDate.bitPattern
        #expect(actual == expected, Comment(rawValue: value))
    }

    @Test func canonicalLogTimestampsMatchFormatterBitForBit() {
        // 디스크 캐시의 기존 시각과 새 파싱 결과가 중복 제거 키로 비교되므로 최하위 비트까지 동일해야 함.
        let formatter = Self.makeReferenceFormatter()
        let boundaries = [
            "1970-01-01T00:00:00.000Z", "1970-01-01T00:00:00.001Z", "2000-02-29T12:00:00.500Z",
            "2024-02-29T23:59:59.999Z", "2026-12-14T00:00:00.000Z", "2026-12-31T23:59:59.999Z",
            "2100-02-28T23:59:59.999Z", "2100-12-31T23:59:59.999Z",
        ]
        for boundary in boundaries {
            Self.expectBitIdentical(boundary, to: formatter)
        }

        var generator = LogTestRandomGenerator(seed: 0x8601)
        for _ in 0..<5_000 {
            let seconds = Int.random(in: 0..<4_133_980_800, using: &generator)  // 1970-01-01 ..< 2101-01-01
            let millisecond = Int.random(in: 0...999, using: &generator)
            let base = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))  // ….000Z
            Self.expectBitIdentical(String(base.dropLast(4)) + String(format: "%03dZ", millisecond), to: formatter)
        }
    }

    @Test func calendarOverflowKeepsFormatterLeniency() {
        // 실제 날짜가 아닌 값은 빠른 경로에서 제외 — 기존 포매터의 이월·거부 결과 유지.
        #expect(EgasuISO8601.date(from: "2026-02-30T00:00:00.000Z")?.timeIntervalSinceReferenceDate == 794_102_400)
        #expect(EgasuISO8601.date(from: "2026-01-01T24:00:00.000Z")?.timeIntervalSinceReferenceDate == 789_004_800)
        Self.expectBitIdentical("2025-02-29T00:00:00.000Z", to: Self.makeReferenceFormatter())
        #expect(EgasuISO8601.date(from: "2026-13-01T00:00:00.000Z") == nil)
        #expect(EgasuISO8601.date(from: "2026-00-10T00:00:00.000Z") == nil)
        #expect(EgasuISO8601.date(from: "2026-01-00T00:00:00.000Z") == nil)
        #expect(EgasuISO8601.date(from: "2026-01-01T23:60:00.000Z") == nil)
        #expect(EgasuISO8601.date(from: "2026-01-01T23:59:60.000Z") == nil)
    }

    @Test func yearsOutsideVerifiedRangeUseFormatter() {
        let formatter = Self.makeReferenceFormatter()
        Self.expectBitIdentical("1969-12-31T23:59:59.999Z", to: formatter)
        Self.expectBitIdentical("2101-01-01T00:00:00.000Z", to: formatter)
    }

    @Test func nonCanonicalFormsStillNormalize() {
        let formatter = Self.makeReferenceFormatter()
        let expected = formatter.date(from: "2026-12-14T09:30:15.120Z")
        #expect(EgasuISO8601.date(from: " 2026-12-14T09:30:15.12Z\n") == expected)
        let truncated = formatter.date(from: "2026-12-14T09:30:15.123Z")
        #expect(EgasuISO8601.date(from: "2026-12-14T09:30:15.123456Z") == truncated)
        #expect(EgasuISO8601.date(from: "2026-12-14 09:30:15.120 UTC") == expected)
        #expect(EgasuISO8601.date(from: "2026-12-14T18:30:15.120+09:00") == expected)
        #expect(EgasuISO8601.date(from: "2026-12-14T09:30:15Z") == formatter.date(from: "2026-12-14T09:30:15.000Z"))
        #expect(EgasuISO8601.date(from: "not a timestamp") == nil)
    }
}
