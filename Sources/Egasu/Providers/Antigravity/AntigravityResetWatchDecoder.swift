import Foundation

/// agyresets.com 상태 응답을 Reset Watch 값으로 변환.
/// 출처가 확률을 제공하지 않으므로 watch 단계별 egasu 고정 확률 사용.
enum AntigravityResetWatchDecoder {
    static let elevatedChancePercent: Double = 50
    static let strongChancePercent: Double = 80
    static let scheduledChancePercent: Double = 99

    enum DecodeError: Error, LocalizedError, CategorizedError {
        case missingActiveWatch
        case invalidChance
        case invalidDeadline

        var errorCategory: ErrorCategory { .decoding }

        var errorDescription: String? {
            switch self {
            case .missingActiveWatch: "Antigravity Reset Watch response has no active_watch"
            case .invalidChance: "Antigravity Reset Watch level or chance was invalid"
            case .invalidDeadline: "Antigravity Reset Watch deadline was invalid"
            }
        }
    }

    /// nil은 표시할 유효 예측 없음.
    /// 예정 정보는 시각 필드가 없어 만료 없이 유지하고, 활성 watch는 기한까지만 유효.
    static func decode(_ body: Data, at date: Date) throws -> CodexResetWatch? {
        let payload = try JSONDecoder().decode(StatusPayload.self, from: body).data
        if let scheduled = payload.scheduledReset {
            return CodexResetWatch(
                chancePercent: scheduledChancePercent,
                deadline: nil,
                isScheduled: true,
                eventID: scheduled.id.map { "scheduled:\($0)" }
            )
        }
        guard let watch = payload.activeWatch else { return nil }
        let chance: Double
        if let reported = watch.resetChancePercent {
            guard reported.isFinite, (0...100).contains(reported) else { throw DecodeError.invalidChance }
            chance = reported
        } else {
            switch watch.level {
            case "elevated": chance = elevatedChancePercent
            case "strong": chance = strongChancePercent
            default: throw DecodeError.invalidChance
            }
        }
        guard let deadline = EgasuISO8601.date(from: watch.expiresAt) else { throw DecodeError.invalidDeadline }
        guard deadline > date else { return nil }
        let observedAt = watch.observedAt.flatMap(EgasuISO8601.date(from:))
        return CodexResetWatch(
            chancePercent: chance,
            deadline: deadline,
            eventID: observedAt.map { "watch-observed:\(EgasuISO8601.string(from: $0))" }
        )
    }

    private struct StatusPayload: Decodable {
        let data: DataPayload
    }

    private struct DataPayload: Decodable {
        let scheduledReset: ScheduledReset?
        let activeWatch: ActiveWatch?

        private enum CodingKeys: String, CodingKey {
            case scheduledReset = "scheduled_reset"
            case activeWatch = "active_watch"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // 키 누락은 형식 변경 — 예측 없음으로 오인하지 않도록 조회 실패 처리.
            guard container.contains(.activeWatch) else { throw DecodeError.missingActiveWatch }
            scheduledReset = try container.decodeIfPresent(ScheduledReset.self, forKey: .scheduledReset)
            activeWatch = try container.decodeIfPresent(ActiveWatch.self, forKey: .activeWatch)
        }
    }

    private struct ScheduledReset: Decodable {
        enum Status: String, Decodable { case scheduled }

        let id: String?
        let status: Status

        private enum CodingKeys: String, CodingKey { case id, status }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let rawID = (try? container.decodeIfPresent(String.self, forKey: .id))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            id = rawID.flatMap { $0.isEmpty ? nil : $0 }
            status = try container.decode(Status.self, forKey: .status)
        }
    }

    private struct ActiveWatch: Decodable {
        let level: String?
        let resetChancePercent: Double?
        let observedAt: String?
        let expiresAt: String

        private enum CodingKeys: String, CodingKey {
            case level
            case resetChancePercent = "reset_chance_percent"
            case observedAt = "observed_at"
            case expiresAt = "expires_at"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            level = try? container.decodeIfPresent(String.self, forKey: .level)
            resetChancePercent = try container.decodeIfPresent(Double.self, forKey: .resetChancePercent)
            observedAt = try? container.decodeIfPresent(String.self, forKey: .observedAt)
            expiresAt = try container.decode(String.self, forKey: .expiresAt)
        }
    }
}
