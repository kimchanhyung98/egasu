import Foundation

/// 프로바이더와 로컬 API가 공유하는 ISO 8601 날짜 해석·서식.
/// 공백 구분·UTC 접미사·다양한 소수 자릿수를 해석 전에 정규화.
enum EgasuISO8601 {
    static func string(from date: Date) -> String {
        formatter(fractionalSeconds: true).string(from: date)
    }

    static func date(from value: String) -> Date? {
        if let date = canonicalUTCMillisecondDate(value) { return date }
        let normalized = normalizeTimestamp(value)
        return formatter(fractionalSeconds: true).date(from: normalized)
            ?? formatter(fractionalSeconds: false).date(from: normalized)
    }

    /// 로그 행마다 쓰는 `yyyy-MM-ddTHH:mm:ss.SSSZ` 형식을 정규식·포매터 없이 계산.
    /// 결과는 포매터와 비트 단위로 같아야 함 — 디스크 캐시의 기존 시각과 중복 제거 키로 비교.
    /// 검증한 1970–2100년의 실제 날짜만 처리. 포매터가 관대하게 해석하는 값(2월 30일, 24시 등)은 nil로 기존 경로에 전달.
    private static func canonicalUTCMillisecondDate(_ value: String) -> Date? {
        var value = value
        return value.withUTF8 { bytes -> Date? in
            guard bytes.count == 24,
                bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"), bytes[10] == UInt8(ascii: "T"),
                bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"), bytes[19] == UInt8(ascii: "."),
                bytes[23] == UInt8(ascii: "Z")
            else { return nil }
            func number(at start: Int, length: Int) -> Int? {
                var result = 0
                for index in start..<(start + length) {
                    let digit = Int(bytes[index]) - Int(UInt8(ascii: "0"))
                    guard (0...9).contains(digit) else { return nil }
                    result = result * 10 + digit
                }
                return result
            }
            guard let year = number(at: 0, length: 4), (1970...2100).contains(year),
                let month = number(at: 5, length: 2), (1...12).contains(month),
                let day = number(at: 8, length: 2),
                let hour = number(at: 11, length: 2), hour < 24,
                let minute = number(at: 14, length: 2), minute < 60,
                let second = number(at: 17, length: 2), second < 60,
                let millisecond = number(at: 20, length: 3)
            else { return nil }
            let daysInMonth: Int
            switch month {
            case 2: daysInMonth = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
            case 4, 6, 9, 11: daysInMonth = 30
            default: daysInMonth = 31
            }
            guard (1...daysInMonth).contains(day) else { return nil }
            // 그레고리력 날짜의 1970-01-01 기준 일수 — 3월 시작 연도로 윤일을 연말에 배치.
            let marchYear = month <= 2 ? year - 1 : year
            let era = marchYear / 400
            let yearOfEra = marchYear - era * 400
            let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            let days = era * 146_097 + dayOfEra - 719_468
            let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second
            // 포매터와 같은 부동소수점 결과를 내는 계산 — 2001년 기준 시각 계산이나 `ISO8601FormatStyle`은 최하위 비트가 달라짐.
            return Date(timeIntervalSince1970: Double(seconds) + Double(millisecond) / 1_000)
        }
    }

    /// 공백 구분·UTC 접미사·긴 소수 초를 지원하는 날짜 문자열 정규화.
    private static func normalizeTimestamp(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        if s.contains(" "),
            let range = s.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#, options: .regularExpression)
        {
            s.replaceSubrange(range, with: s[range].replacingOccurrences(of: " ", with: "T"))
        }
        if s.hasSuffix(" UTC") {
            s = String(s.dropLast(4)) + "Z"
        }

        if let match = s.range(
            of: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#,
            options: .regularExpression
        ) {
            let matched = String(s[match])
            return normalizeFractionalISO(matched, assumeUTC: false)
        }
        if let match = s.range(of: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?$"#, options: .regularExpression) {
            let matched = String(s[match])
            return normalizeFractionalISO(matched, assumeUTC: true)
        }

        return s
    }

    private static func normalizeFractionalISO(_ value: String, assumeUTC: Bool) -> String {
        let pattern = #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
            match.numberOfRanges >= 2,
            let headRange = Range(match.range(at: 1), in: value)
        else {
            return assumeUTC && !value.hasSuffix("Z") ? value + "Z" : value
        }

        let head = String(value[headRange])
        var frac = ""
        if match.numberOfRanges > 2, match.range(at: 2).location != NSNotFound,
            let fracRange = Range(match.range(at: 2), in: value)
        {
            var digits = String(value[fracRange]).dropFirst()
            if digits.count > 3 {
                digits = digits.prefix(3)
            }
            while digits.count < 3 {
                digits.append("0")
            }
            frac = ".\(digits)"
        }

        var tz = "Z"
        if !assumeUTC, match.numberOfRanges > 3, match.range(at: 3).location != NSNotFound,
            let tzRange = Range(match.range(at: 3), in: value)
        {
            tz = String(value[tzRange])
        }

        return head + frac + tz
    }

    // 생성 비용을 줄이도록 두 고정 설정의 ISO8601DateFormatter 공유. 생성 후 설정은 변경하지 않음.
    private nonisolated(unsafe) static let fractionalFormatter = makeFormatter(fractionalSeconds: true)
    private nonisolated(unsafe) static let plainFormatter = makeFormatter(fractionalSeconds: false)

    private static func formatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        fractionalSeconds ? fractionalFormatter : plainFormatter
    }

    private static func makeFormatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions =
            fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }
}
