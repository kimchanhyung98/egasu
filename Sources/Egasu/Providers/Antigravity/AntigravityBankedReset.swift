import Foundation

/// 할당량 요약의 `bankedResets` 항목 — 사용하면 해당 bucket 한도를 즉시 초기화하는 보관 초기화권.
struct AntigravityBankedReset: Hashable, Sendable {
    enum IneligibleReason: Hashable, Sendable {
        case usageBelowThreshold
        case planManagerOnly
        case other
    }

    let resetID: String
    let label: String?
    let expiresAt: Date?
    let claimable: Bool
    let ineligibleReason: IneligibleReason?
    let remainingCount: Int

    /// 표시 개수 — proto3 JSON은 0·false를 생략하므로 사용 가능 항목은 최소 1개로 계산.
    var availableCount: Int { max(remainingCount, claimable ? 1 : 0) }
}

/// 요약을 받은 출처 — claim은 같은 출처 하나로만 실행하고 다른 서버로 넘기지 않음.
enum AntigravityBankedResetOrigin: Hashable, Sendable {
    case languageServer(AntigravityLanguageServerSource)
    case cloudCode(base: String)
}

/// 실행 중인 language server 종류 — claim 시점에 같은 종류를 다시 탐색.
enum AntigravityLanguageServerSource: Hashable, Sendable {
    case app
    case cli

    var options: LanguageServerDiscovery.Options {
        switch self {
        case .app:
            LanguageServerDiscovery.Options(
                processName: "language_server",
                markers: ["antigravity", "antigravity-ide"],
                csrfFlag: "--csrf_token",
                portFlag: "--extension_server_port",
                csrfRequired: true
            )
        case .cli:
            LanguageServerDiscovery.Options(
                processName: "agy",
                markers: [],
                csrfFlag: "--csrf_token",
                portFlag: nil,
                csrfRequired: false
            )
        }
    }
}

/// 현재 응답의 초기화권과 출처. 디스크 캐시·공유 출력·iCloud에서 제외.
struct AntigravityBankedResetState: Hashable, Sendable {
    let resets: [AntigravityBankedReset]
    let origin: AntigravityBankedResetOrigin

    var availableCount: Int { resets.reduce(0) { $0 + $1.availableCount } }
}

enum AntigravityBankedResetParser {
    static let metricLabel = "Banked Resets"

    /// nil은 응답에 `bankedResets` 키 없음 — 행 미표시.
    static func parse(_ body: Data) -> [AntigravityBankedReset]? {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        let summary = (root["response"] as? [String: Any]) ?? root
        guard let raw = summary["bankedResets"] ?? summary["banked_resets"] else { return nil }
        guard let items = raw as? [[String: Any]] else {
            AppLog.warn(LogTag.plugin("antigravity"), "banked resets field has an unexpected shape")
            return nil
        }
        var resets: [AntigravityBankedReset] = []
        for item in items {
            guard let reset = entry(item) else {
                AppLog.warn(LogTag.plugin("antigravity"), "skipping banked reset without a usable id")
                continue
            }
            resets.append(reset)
        }
        return resets
    }

    /// 서버 우선순위상 처음 키가 있는 응답 하나만 사용 — 서버 간 목록 병합 금지.
    static func firstState(bodies: [Data], bases: [String]) -> AntigravityBankedResetState? {
        for (body, base) in zip(bodies, bases) {
            if let resets = parse(body) { return .init(resets: resets, origin: .cloudCode(base: base)) }
        }
        return nil
    }

    /// 개수 행 — 각 만료 시각은 개수만큼 반복해 기존 초기화권 표시 규칙과 맞춤.
    static func line(for resets: [AntigravityBankedReset]) -> MetricLine {
        let count = resets.reduce(0) { $0 + $1.availableCount }
        let expiries = resets.flatMap { reset in
            reset.expiresAt.map { Array(repeating: $0, count: reset.availableCount) } ?? []
        }
        return .values(
            label: metricLabel,
            values: [MetricValue(number: Double(count), kind: .count, label: "available")],
            expiriesAt: expiries.sorted()
        )
    }

    private static func entry(_ item: [String: Any]) -> AntigravityBankedReset? {
        guard let resetID = string(item, "resetId", "reset_id") else { return nil }
        let reason = string(item, "ineligibleReason", "ineligible_reason").flatMap(ineligibleReason)
        let claimable = (item["claimable"] as? Bool) ?? false
        return AntigravityBankedReset(
            resetID: resetID,
            label: string(item, "displayLabel", "display_label"),
            expiresAt: string(item, "expireTime", "expire_time").flatMap(EgasuISO8601.date(from:)),
            claimable: claimable,
            ineligibleReason: claimable ? nil : reason,
            remainingCount: max(0, int(item["remainingCount"] ?? item["remaining_count"]) ?? 0)
        )
    }

    /// enum 전체 이름·짧은 이름 모두 허용. 알 수 없는 값은 일반 사유로 표시.
    static func ineligibleReason(_ raw: String) -> AntigravityBankedReset.IneligibleReason? {
        let prefix = "QUOTA_SUMMARY_BANKED_RESET_INELIGIBLE_REASON_"
        let name = raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        switch name {
        case "UNSPECIFIED", "0": return nil
        case "USAGE_BELOW_THRESHOLD", "1": return .usageBelowThreshold
        case "PLAN_MANAGER_ONLY", "2": return .planManagerOnly
        default: return .other
        }
    }

    private static func string(_ item: [String: Any], _ keys: String...) -> String? {
        for key in keys {
            if let value = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            let double = number.doubleValue
            return double.isFinite ? Int(exactly: double.rounded(.down)) : nil
        case let text as String: return Int(text)
        default: return nil
        }
    }
}
