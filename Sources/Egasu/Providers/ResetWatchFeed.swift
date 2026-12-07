import Foundation

/// 공개 Reset Watch 출처 — 프로바이더별 엔드포인트·응답 형식·알림 문구.
enum ResetWatchFeed: String, CaseIterable, Sendable {
    case codex
    case antigravity

    var providerID: String { rawValue }
    var metricID: String { "\(rawValue).resetWatch" }

    var statusEndpoint: URL {
        switch self {
        case .codex: URL(string: "https://codex-resets.com/api/v1/status")!
        case .antigravity: URL(string: "https://agyresets.com/api/v1/status")!
        }
    }

    /// 커뮤니티 투표율 집계 — 투표 기능이 없는 출처는 nil.
    var votesEndpoint: URL? {
        switch self {
        case .codex: URL(string: "https://codex-resets.com/api/watch/votes")!
        case .antigravity: nil
        }
    }

    var hasCommunityVotes: Bool { votesEndpoint != nil }

    var settingLabel: String {
        switch self {
        case .codex: L10n.metrics("Codex Reset Watch")
        case .antigravity: L10n.metrics("Antigravity Reset Watch")
        }
    }

    /// 이미 통지한 이벤트 식별자 저장 키.
    var deliveredKey: String { "openusage.notifications.\(rawValue)ResetWatch.delivered.v1" }

    var scheduledNotificationBody: String {
        switch self {
        case .codex: L10n.metrics("A community report lists an upcoming Codex reset.")
        case .antigravity: L10n.metrics("A public report lists an upcoming Antigravity reset.")
        }
    }

    var forecastNotificationBody: String {
        switch self {
        case .codex: L10n.metrics("A new community forecast for a Codex reset is available.")
        case .antigravity: L10n.metrics("A new public forecast for an Antigravity reset is available.")
        }
    }
}
