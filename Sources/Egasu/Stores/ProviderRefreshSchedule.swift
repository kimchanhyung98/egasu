import Foundation
import Observation

/// 대상별 다음 조회와 실패 대기 관리 — 타이머 조회는 정기 조회를 대체하지 않음.
@MainActor
@Observable
final class ProviderRefreshSchedule {
    nonisolated static let didChange = Notification.Name("UsageRefreshScheduleDidChange")
    static let failureRetryBackoff: TimeInterval = 60
    /// 서버가 지정한 재시도 시각의 상한.
    static let maximumServerRetryWait: TimeInterval = 3600

    private let now: () -> Date
    private let monotonicNow: () -> TimeInterval
    private(set) var dates: [String: Date] = [:]
    @ObservationIgnored private var updatedAt: [String: TimeInterval] = [:]
    @ObservationIgnored private var retryAfter: [String: Date] = [:]
    /// 실패 응답이 지정한 재시도 시각 — 시계 변경 시 새 시각 기준 상한으로 보정.
    struct ServerRetry: Equatable {
        var deadline: Date
        let identity: Data?
        // 같은 로그인·기한이라도 다음 실패 전에 시작한 로그인 확인 결과는 폐기.
        var attemptID = UUID()
    }
    private var serverRetries: [String: ServerRetry] = [:]
    @ObservationIgnored private var needsScheduledRefresh: Set<String> = []

    init(now: @escaping () -> Date, monotonicNow: @escaping () -> TimeInterval) {
        self.now = now
        self.monotonicNow = monotonicNow
    }

    func date(for providerID: String, usageRetryAfter: Date?) -> Date? {
        [dates[providerID], retryAfter[providerID], serverRetries[providerID]?.deadline, usageRetryAfter]
            .compactMap { $0 }.max()
    }

    func activeServerRetry(for providerID: String) -> ServerRetry? {
        guard let retry = serverRetries[providerID], retry.deadline > now() else { return nil }
        return retry
    }

    /// 서버가 지정한 대기 중에만 실제 정기 조회가 가능한 가장 이른 시각 표시.
    func pendingServerRetry(for providerID: String) -> Date? {
        guard activeServerRetry(for: providerID) != nil else { return nil }
        return date(for: providerID, usageRetryAfter: nil)
    }

    func requiresScheduledRefresh(_ providerID: String, trigger: RefreshTrigger) -> Bool {
        trigger == .scheduled && needsScheduledRefresh.contains(providerID)
    }

    func isBackedOff(_ providerID: String, force: Bool) -> Bool {
        guard !force else { return false }
        return activeServerRetry(for: providerID) != nil || retryAfter[providerID].map { now() < $0 } == true
    }

    func reusedCache(_ snapshot: ProviderSnapshot, trigger: RefreshTrigger) {
        guard trigger == .scheduled else { return }
        dates[snapshot.providerID] = snapshot.freshnessDate.addingTimeInterval(
            RefreshSetting.interval(for: snapshot.providerID)
        )
    }

    func attempted(_ providerID: String, trigger: RefreshTrigger) {
        guard trigger == .scheduled || dates[providerID] == nil else { return }
        updatedAt[providerID] = monotonicNow()
        dates[providerID] = now().addingTimeInterval(RefreshSetting.interval(for: providerID))
    }

    /// 일반 실패는 60초 보류. 서버가 지정한 미래 시각은 최대 1시간까지 별도로 보류.
    func failed(_ providerID: String, serverRetryAt retryAt: Date? = nil, identity: Data? = nil) {
        let now = now()
        retryAfter[providerID] = now.addingTimeInterval(Self.failureRetryBackoff)
        serverRetries[providerID]?.attemptID = UUID()
        // 수동 재시도의 일시적인 실패로 같은 로그인에 적용된 서버 대기를 단축하지 않음.
        guard let retryAt, retryAt > now else {
            if let previous = serverRetries[providerID], previous.deadline <= now { serverRetries[providerID] = nil }
            return
        }
        let deadline = min(retryAt, now.addingTimeInterval(Self.maximumServerRetryWait))
        if let previous = serverRetries[providerID], previous.identity == identity, previous.deadline >= deadline {
            return
        }
        serverRetries[providerID] = ServerRetry(deadline: deadline, identity: identity)
    }

    func succeeded(_ snapshot: ProviderSnapshot, trigger: RefreshTrigger, unresolvedIdentity: Bool) {
        let providerID = snapshot.providerID
        retryAfter[providerID] = nil
        serverRetries[providerID] = nil
        if trigger == .weeklyTimerCheck || trigger == .weeklyTimer {
            needsScheduledRefresh.insert(providerID)
        } else {
            needsScheduledRefresh.remove(providerID)
        }
        if unresolvedIdentity {
            let deadline = snapshot.freshnessDate.addingTimeInterval(RefreshSetting.interval(for: providerID))
            if (dates[providerID] ?? .distantPast) < deadline {
                dates[providerID] = deadline
                updatedAt[providerID] = monotonicNow()
            }
        }
    }

    func clear(_ providerID: String) {
        retryAfter[providerID] = nil
        serverRetries[providerID] = nil
        dates[providerID] = nil
        updatedAt[providerID] = nil
    }

    /// 시계 변경 후 완료한 조회와 계정별 서버 대기는 유지. 실패 응답의 대기는 새 시각 기준 상한으로 보정.
    func rebase(providerIDs: [String], at date: Date, clockChangedAt: TimeInterval) {
        for id in providerIDs {
            if let updatedAt = updatedAt[id], updatedAt >= clockChangedAt { continue }
            dates[id] = date
            needsScheduledRefresh.insert(id)
            if let deadline = retryAfter[id] {
                retryAfter[id] = min(deadline, date.addingTimeInterval(Self.failureRetryBackoff))
            }
            if let deadline = serverRetries[id]?.deadline {
                serverRetries[id]?.deadline = min(deadline, date.addingTimeInterval(Self.maximumServerRetryWait))
            }
        }
    }

    func retain(liveIDs: Set<String>, discardedSnapshotIDs: Set<String>, keepsState: (String) -> Bool) {
        needsScheduledRefresh.formIntersection(liveIDs)
        retryAfter = retryAfter.filter { keepsState($0.key) }
        serverRetries = serverRetries.filter { keepsState($0.key) }
        dates = dates.filter { keepsState($0.key) && !discardedSnapshotIDs.contains($0.key) }
        updatedAt = updatedAt.filter { keepsState($0.key) && !discardedSnapshotIDs.contains($0.key) }
    }
}
