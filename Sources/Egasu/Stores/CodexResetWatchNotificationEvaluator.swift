import Foundation

/// 공개 리셋 예측·예정의 전역 알림 — 계정 수와 무관하게 출처·이벤트별 전달 기록 유지.
@MainActor
final class CodexResetWatchNotificationEvaluator {
    static var settingLabel: String { ResetWatchFeed.codex.settingLabel }

    typealias Post = @MainActor (String, String, String, String, @MainActor () -> Bool) async -> Bool

    let feed: ResetWatchFeed
    private let defaults: UserDefaults
    let isEnabled: @MainActor () -> Bool
    private let now: @MainActor () -> Date
    private let post: Post
    private var deliveredIDs: [String]
    private var enabled: Bool
    private static let claudeStartKey = "openusage.notifications.claudeResetAnnouncements.startedAt"
    private static let pendingClaudeKey = "openusage.notifications.claudeResetAnnouncements.pending"
    private var claudeStart: Date?
    private var pendingClaude: Set<String> = []
    private var generation = 0
    private var latestResult = CodexResetWatchResult()
    private var needsEvaluation = false
    private var deliveryTask: Task<Void, Never>?

    init(
        feed: ResetWatchFeed = .codex,
        defaults: UserDefaults = .standard,
        isEnabled: @escaping @MainActor () -> Bool,
        now: @escaping @MainActor () -> Date = Date.init,
        post: @escaping Post = { id, title, subtitle, body, isCurrent in
            await AppNotifications.shared.post(
                idPrefix: id,
                title: title,
                subtitle: subtitle,
                body: body,
                isCurrent: isCurrent
            )
        }
    ) {
        self.feed = feed
        self.defaults = defaults
        self.isEnabled = isEnabled
        self.now = now
        self.post = post
        self.deliveredIDs = defaults.stringArray(forKey: feed.deliveredKey) ?? []
        self.enabled = isEnabled()
        updateClaudeStart()
    }

    /// 처음 켰을 때 기존 완료 공지는 제외하고, 앱을 다시 열면 마지막 활성 구간을 이어서 비교.
    private func updateClaudeStart() {
        guard feed == .claude else { return }
        claudeStart = enabled ? (defaults.object(forKey: Self.claudeStartKey) as? Date ?? now()) : nil
        defaults.set(claudeStart, forKey: Self.claudeStartKey)
        pendingClaude = enabled ? Set(defaults.stringArray(forKey: Self.pendingClaudeKey) ?? []) : []
        if !enabled { defaults.removeObject(forKey: Self.pendingClaudeKey) }
    }

    /// 설정을 바꾸면 대기 결과를 비우고 전달 중 사용하는 세대 토큰을 무효화.
    func configurationDidChange() {
        let current = isEnabled()
        guard current != enabled else { return }
        enabled = current
        updateClaudeStart()
        generation &+= 1
        latestResult = CodexResetWatchResult()
        needsEvaluation = false
    }

    /// 전달 중 도착한 결과는 최신 값으로 병합하며, 실패한 전달은 다음 조회에서 재시도.
    @discardableResult
    func receive(_ result: CodexResetWatchResult) -> Task<Void, Never> {
        configurationDidChange()
        latestResult = result
        // 활성 기간에 본 예고는 공지 시각이 설정을 켜기 전이어도 확인 단계까지 추적.
        if feed == .claude, enabled, !result.refreshFailed, !result.refreshCancelled {
            let date = now()
            let tracked = Set(
                result.announcements.compactMap { event -> String? in
                    if pendingClaude.contains(event.id) { return event.id }
                    guard !event.isConfirmed, event.effectiveAt.map({ $0 > date }) != false else { return nil }
                    return event.id
                }
            )
            if tracked != pendingClaude {
                pendingClaude = tracked
                defaults.set(tracked.sorted(), forKey: Self.pendingClaudeKey)
            }
        }
        if isEnabled(), !result.refreshFailed, !result.refreshCancelled,
            let watch = result.watch, watch.eventID == nil
        {
            AppLog.warn(
                .notifications,
                "Skipping \(feed.rawValue) Reset Watch notification: event identity unavailable"
            )
        }
        needsEvaluation = true
        if let deliveryTask { return deliveryTask }
        let task = Task<Void, Never> { [weak self] in
            await self?.evaluatePendingResults()
        }
        deliveryTask = task
        return task
    }

    private func evaluatePendingResults() async {
        defer { deliveryTask = nil }
        while needsEvaluation, !Task.isCancelled {
            needsEvaluation = false
            let deliveryGeneration = generation
            for notice in candidates() {
                guard generation == deliveryGeneration, !Task.isCancelled else { break }
                let identifiers = notice.identifiers
                guard currentNotice(matching: identifiers) != nil else { continue }
                if !identifiers.isDisjoint(with: deliveredIDs) {
                    remember(identifiers)
                    continue
                }
                let delivered = await post(
                    feed.metricID,
                    feed.settingLabel,
                    notice.subtitle,
                    notice.scheduled ? feed.scheduledNotificationBody : feed.unscheduledNotificationBody
                ) { [self] in
                    !Task.isCancelled && generation == deliveryGeneration
                        && currentNotice(matching: identifiers) != nil
                }
                guard delivered, generation == deliveryGeneration, let current = currentNotice(matching: identifiers)
                else { continue }
                remember(identifiers.union(current.identifiers))
            }
        }
    }

    private struct Notice {
        let identifiers: Set<String>
        let scheduled: Bool
        let subtitle: String
    }

    private func currentNotice(matching ids: Set<String>) -> Notice? {
        candidates().first { !$0.identifiers.isDisjoint(with: ids) }
    }

    private func remember(_ identifiers: Set<String>) {
        let previous = deliveredIDs.filter { !identifiers.contains($0) }
        let updated = Array((previous + identifiers.sorted()).suffix(128))
        guard updated != deliveredIDs else { return }
        deliveredIDs = updated
        defaults.set(deliveredIDs, forKey: feed.deliveredKey)
    }

    private func candidates() -> [Notice] {
        guard isEnabled(), !latestResult.refreshFailed, !latestResult.isAbsent, !latestResult.refreshCancelled
        else { return [] }
        let date = now()
        if feed == .claude {
            guard let claudeStart else { return [] }
            return latestResult.announcements.compactMap { event in
                if event.isConfirmed {
                    guard
                        event.isNewConfirmation(
                            since: claudeStart,
                            now: date,
                            wasPending: pendingClaude.contains(event.id)
                        )
                    else { return nil }
                } else {
                    guard !deliveredIDs.contains(event.confirmedID),
                        event.effectiveAt.map({ $0 > date }) != false
                    else { return nil }
                }
                return Notice(
                    identifiers: [event.eventID],
                    scheduled: !event.isConfirmed,
                    subtitle: event.isConfirmed ? L10n.metrics("Reset Announcement") : L10n.metrics("Scheduled Reset")
                )
            }
        }
        guard let watch = latestResult.watch, let eventID = watch.eventID, !eventID.isEmpty,
            watch.chancePercent > 0, !watch.isExpired(at: date), watch.deadline.map({ $0 > date }) != false
        else { return [] }
        return [
            Notice(
                identifiers: Set([eventID] + watch.eventAliases),
                scheduled: watch.isScheduled,
                subtitle: watch.isScheduled ? L10n.metrics("Scheduled Reset") : L10n.metrics("Reset Forecast")
            )
        ]
    }
}
