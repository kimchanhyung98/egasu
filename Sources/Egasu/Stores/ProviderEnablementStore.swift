import Foundation
import Observation

/// 프로바이더 활성화 상태 — 활성 목록 키가 없으면 구형 비활성 목록을 읽어 저장 형식 호환.
/// 알려진 프로바이더 목록으로 사용자의 비활성화와 신규 프로바이더 구분.
/// 새 프로바이더 탐지는 알려진 목록에 없는 항목만 처리하여 이미 확인한 항목의 사용자 선택 보존.
@MainActor
@Observable
final class ProviderEnablementStore {
    private static let disabledStorageKey = "openusage.disabledProviders.v1"
    private static let enabledStorageKey = "openusage.enabledProviders.v1"
    private static let knownStorageKey = "openusage.knownProviders.v1"
    private static let initialDetectionPendingKey = "openusage.initialProviderDetectionPending.v1"
    private static let initialDetectionUserChangeKey = "openusage.initialProviderDetectionUserChange.v1"

    /// 갱신 루프 조기 재개 신호 — 활성 프로바이더 변경 또는 구형 방식에서 활성 목록 방식으로 전환 시 게시.
    /// 전체 UserDefaults 변경 알림은 구독하지 않음 — 무관한 저장으로 불필요한 갱신 방지.
    /// 불변 Sendable 상수이므로 nonisolated에서 메인 액터 전환 없이 접근 가능.
    nonisolated static let didChangeNotification = Notification.Name("ProviderEnablementDidChange")

    /// 비활성 프로바이더를 켤 때 호출 — 갱신 재개 전에 일반 실패 대기를 해제.
    var onProviderEnabled: (@MainActor (String) -> Void)?
    /// 활성화 변경 후 호출 — 갱신 계획과 Reset Watch 상태를 갱신하고 iCloud 문서 쓰기 예약.
    var onChange: (@MainActor () -> Void)?

    /// 구형 방식의 비활성 프로바이더 목록 — 활성 목록 방식에서는 빈 집합.
    private(set) var disabledIDs: Set<String>
    /// 활성 프로바이더 목록 — nil이면 구형 비활성 목록 방식.
    private(set) var enabledIDs: Set<String>?
    /// 이 설치에서 확인한 프로바이더 ID — 설정 이전·첫 실행 초기화 후 새 항목을 계속 추가.
    private(set) var knownIDs: Set<String>
    private(set) var isInitialDetectionPending: Bool
    /// 첫 탐지 중 사용자 조작으로 활성 목록이 바뀐 적이 있는지 — 목록이 초기 조합으로 돌아와도 탐지 결과보다 우선.
    private(set) var hasUserChangeDuringInitialDetection: Bool
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let enabled = defaults.stringArray(forKey: Self.enabledStorageKey) {
            self.enabledIDs = Set(enabled)
            self.disabledIDs = []
        } else {
            self.enabledIDs = nil
            self.disabledIDs = Set(defaults.stringArray(forKey: Self.disabledStorageKey) ?? [])
        }
        self.knownIDs = Set(defaults.stringArray(forKey: Self.knownStorageKey) ?? [])
        self.isInitialDetectionPending = defaults.bool(forKey: Self.initialDetectionPendingKey)
        self.hasUserChangeDuringInitialDetection = defaults.bool(forKey: Self.initialDetectionUserChangeKey)
    }

    func setInitialDetectionPending(_ pending: Bool) {
        isInitialDetectionPending = pending
        defaults.set(pending, forKey: Self.initialDetectionPendingKey)
        guard !pending, hasUserChangeDuringInitialDetection else { return }
        hasUserChangeDuringInitialDetection = false
        defaults.removeObject(forKey: Self.initialDetectionUserChangeKey)
    }

    /// 사용자 조작의 활성화 변경. 첫 탐지 중 활성 목록이 실제로 바뀌면 재시작 후 재탐지까지 기록 유지.
    func setEnabledByUser(_ enabled: Bool, for id: String) {
        let enabledBefore = enabledIDs
        let disabledBefore = disabledIDs
        setEnabled(enabled, for: id)
        guard isInitialDetectionPending, !hasUserChangeDuringInitialDetection,
            enabledIDs != enabledBefore || disabledIDs != disabledBefore
        else { return }
        hasUserChangeDuringInitialDetection = true
        defaults.set(true, forKey: Self.initialDetectionUserChangeKey)
    }

    func isEnabled(_ id: String) -> Bool {
        if let enabledIDs { return enabledIDs.contains(id) }
        return !disabledIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        if var ids = enabledIDs {
            // 알려진 목록을 초기화한 설치에서는 같은 상태를 선택해도 신규 탐지보다 우선.
            if !knownIDs.isEmpty { registerKnownProviders([id]) }
            if enabled { ids.insert(id) } else { ids.remove(id) }
            guard ids != enabledIDs else { return }
            enabledIDs = ids
            defaults.set(Array(ids), forKey: Self.enabledStorageKey)
        } else {
            let before = disabledIDs
            if enabled {
                disabledIDs.remove(id)
            } else {
                disabledIDs.insert(id)
            }
            guard disabledIDs != before else { return }
            defaults.set(Array(disabledIDs), forKey: Self.disabledStorageKey)
        }
        // 갱신 재개 알림 전에 일반 실패 대기를 해제하여 재시도 가능 상태로 전환.
        if enabled { onProviderEnabled?(id) }
        onChange?()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    /// 전달된 ID를 알려진 목록에 기록하고 새 항목 반환 — 활성화 변경·알림 없음.
    @discardableResult
    func registerKnownProviders(_ ids: Set<String>) -> Set<String> {
        let new = ids.subtracting(knownIDs)
        guard !new.isEmpty else { return [] }
        knownIDs.formUnion(new)
        defaults.set(Array(knownIDs), forKey: Self.knownStorageKey)
        return new
    }

    /// 활성 목록 방식으로 전환하여 전달된 ID만 활성화 — 신규 설치 초기화용.
    /// 새로 켠 프로바이더마다 `onProviderEnabled` 호출. 최초 전환 또는 이후 목록 변경 시 알림 게시.
    func seedEnabledProviders(_ ids: Set<String>) {
        let newlyEnabled = ids.filter { !isEnabled($0) }
        let changed = enabledIDs != ids
        enabledIDs = ids
        disabledIDs = []
        defaults.set(Array(ids), forKey: Self.enabledStorageKey)
        guard changed else { return }
        for id in newlyEnabled.sorted() { onProviderEnabled?(id) }
        onChange?()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}
