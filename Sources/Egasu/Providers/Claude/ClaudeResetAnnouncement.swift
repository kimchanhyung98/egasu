import Foundation

/// Claude Resets의 공개 한도 공지. 개인 한도와 초기화권 지급 내역은 제외.
struct ClaudeResetAnnouncement: Equatable, Sendable {
    let id: String
    let reportedAt: Date
    var announcedOn: String? = nil
    let isConfirmed: Bool
    let effectiveAt: Date?

    var upcomingID: String { "announced:\(id)" }
    var confirmedID: String { "confirmed:\(id)" }
    var eventID: String { isConfirmed ? confirmedID : upcomingID }

    /// 공식 적용 시각이 없고 일자만 공개된 경우 과거 공지의 뒤늦은 등록을 새 소식에서 제외.
    func isNewConfirmation(since start: Date, now: Date, wasPending: Bool) -> Bool {
        if let effectiveAt { return effectiveAt >= start && effectiveAt <= now }
        if wasPending { return true }
        if let announcedOn, announcedOn < start.formatted(.iso8601.year().month().day()) { return false }
        return reportedAt >= start
    }

    static func decode(_ body: Data) throws -> [Self] {
        let status = try JSONDecoder().decode(Response.self, from: body).data
        let latest = status.latest_reset.map { [$0] } ?? status.latest_ambiguous ?? []
        var events = try latest.compactMap { try $0.announcement(confirmed: true) }
        if let upcoming = try status.announced_reset?.announcement(confirmed: false),
            !events.contains(where: { $0.id == upcoming.id })
        {
            events.append(upcoming)
        }
        return events
    }

    private struct Response: Decodable {
        let data: Status
    }

    private struct Status: Decodable {
        let announced_reset: Event?
        let latest_reset: Event?
        let latest_ambiguous: [Event]?

        private enum CodingKeys: CodingKey { case announced_reset, latest_reset, latest_ambiguous }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // 명시적인 null과 응답 형식 변경을 구분.
            announced_reset = try values.decode(Event?.self, forKey: .announced_reset)
            latest_reset = try values.decode(Event?.self, forKey: .latest_reset)
            latest_ambiguous = try values.decode([Event]?.self, forKey: .latest_ambiguous)
        }
    }

    private struct Event: Decodable {
        let id: String
        let kind: String
        let event_status: String
        let announced_at: String?
        let announced_on: String?
        let first_published_at: String
        let effective_at: String?

        func announcement(confirmed: Bool) throws -> ClaudeResetAnnouncement? {
            guard kind == "usage_reset", event_status == (confirmed ? "confirmed" : "announced") else { return nil }
            let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
            // 날짜만 공지된 경우 임의의 자정 대신 공개 피드에 처음 게시된 시각으로 비교.
            guard !id.isEmpty, let announced = EgasuISO8601.date(from: announced_at ?? first_published_at) else {
                throw URLError(.cannotParseResponse)
            }
            let effective = effective_at.flatMap(EgasuISO8601.date)
            guard effective_at == nil || effective != nil else { throw URLError(.cannotParseResponse) }
            return .init(
                id: id,
                reportedAt: announced,
                announcedOn: announced_at == nil ? announced_on : nil,
                isConfirmed: confirmed,
                effectiveAt: effective
            )
        }
    }
}
