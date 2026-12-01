import Observation
import SwiftUI

/// 패널 안 화면 — Accounts·Settings는 대시보드를 제자리 교체, Esc는 한 단계씩 뒤로.
enum PopoverScreen: Hashable, Sendable {
    case dashboard
    case accounts
    case settings

    /// 화면 전환 방향 — 높은 순위는 trailing, 낮은 순위는 leading에서 진입.
    var slideRank: Int {
        switch self {
        case .dashboard: 0
        case .accounts: 1
        case .settings: 2
        }
    }
}

/// Settings 탭 — 탭 막대의 SF Symbol과 제목.
enum SettingsTab: Hashable, Sendable, CaseIterable {
    case general, display, alerts, advanced, labs

    static func visible(betaUpdatesEnabled: Bool) -> [Self] {
        allCases.filter { $0 != .labs || betaUpdatesEnabled }
    }

    var title: String {
        switch self {
        case .general: L10n.settings("General")
        case .display: L10n.settings("Display")
        case .alerts: L10n.settings("Alerts")
        case .advanced: L10n.settings("Advanced")
        case .labs: L10n.settings("Labs")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .display: "macwindow"
        case .alerts: "bell"
        case .advanced: "terminal"
        case .labs: "flask"
        }
    }
}

/// 패널 탐색 상태 단일 출처 — 화면, 대시보드 탭, Settings 탭, 계정 상세·추가 시트, 표시 여부.
/// UI 전용이라 저장하지 않음.
@MainActor
@Observable
final class PopoverState {
    var screen = PopoverScreen.dashboard {
        didSet {
            guard screen != oldValue else { return }
            // onChange는 한 프레임 늦으므로 전환 이전 화면을 동기 기록하여 다음 렌더링부터 이동 효과 적용.
            screenSlideFrom = oldValue
            departingAccountDetailID = oldValue == .accounts ? accountDetailID : nil
            screenSlideID += 1
            if screen != .accounts {
                accountDetailID = nil
                isAddingAccount = false
            }
        }
    }
    private(set) var screenSlideFrom = PopoverScreen.dashboard
    private(set) var screenSlideID = 0
    private var departingAccountDetailID: String?

    /// 화면을 떠나는 동안에도 헤더·본문·푸터가 같은 계정 페이지를 그리도록 유지.
    func displayedAccountDetail(on page: PopoverScreen) -> String? {
        guard page == .accounts else { return nil }
        return screen == .accounts ? accountDetailID : departingAccountDetailID
    }

    /// Accounts 화면에서 상세를 연 계정(카드 ID) — nil이면 목록.
    var accountDetailID: String?
    var isAddingAccount = false
    /// 브라우저 재로그인이 진행 중인 등록 계정 — 취소 처리가 끝날 때까지 외부 클릭으로 닫지 않음.
    private(set) var signingInAgainAccountID: String?
    /// 취소된 계정 추가의 정리가 끝날 때까지 새 추가 로그인 차단.
    private(set) var isSigningInForNewAccount = false
    private var isTerminating = false
    @ObservationIgnored private var reSignInTask: Task<Void, Never>?
    @ObservationIgnored private var addAccountTask: Task<Void, Never>?
    var hasRunningAccountSignIn: Bool { reSignInTask != nil || addAccountTask != nil }
    private let displaySettings: DisplaySettingsStore
    private var selectedDashboardTab: DashboardTab
    var showsDashboardTabs: Bool { displaySettings.hasVisiblePriorityConditions }

    /// 표시 조건이 모두 꺼져 있는 동안에도 마지막 탭 선택을 보존.
    var dashboardTab: DashboardTab {
        get { showsDashboardTabs ? selectedDashboardTab : .allUsage }
        set { selectedDashboardTab = newValue }
    }
    var settingsTab = SettingsTab.general
    /// 패널 표시 여부 — makeKeyAndOrderFront·orderOut과 동기 변경.
    /// 창 가림·키 창 상태로 추정하지 않음 — Space 전환 중 잠깐 가려지는 상태와 닫힘 구분.
    var popoverShown = false {
        didSet {
            if !popoverShown {
                reSignInTask?.cancel()
                if let addAccountTask {
                    isAddingAccount = false
                    addAccountTask.cancel()
                }
            }
        }
    }

    func startReSignIn(for profileID: String, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isTerminating, popoverShown, reSignInTask == nil else { return nil }
        signingInAgainAccountID = profileID
        let task = Task {
            defer {
                signingInAgainAccountID = nil
                reSignInTask = nil
            }
            if !Task.isCancelled { await operation() }
        }
        reSignInTask = task
        return task
    }

    func startAddingAccount(operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isTerminating, popoverShown, addAccountTask == nil else { return nil }
        isSigningInForNewAccount = true
        let task = Task {
            defer {
                isSigningInForNewAccount = false
                addAccountTask = nil
            }
            if !Task.isCancelled { await operation() }
        }
        addAccountTask = task
        return task
    }

    func beginSignInShutdown() -> [Task<Void, Never>] {
        isTerminating = true
        let tasks = [reSignInTask, addAccountTask].compactMap { $0 }
        for task in tasks { task.cancel() }
        return tasks
    }

    let shareNotice = TransientNotice<Bool>(clearedValue: false, timeout: .seconds(2.5))

    init(
        dashboardTab: DashboardTab? = nil,
        defaults: UserDefaults = .standard,
        displaySettings: DisplaySettingsStore? = nil
    ) {
        self.displaySettings = displaySettings ?? DisplaySettingsStore(defaults: defaults)
        selectedDashboardTab = dashboardTab ?? .preferred(in: defaults)
    }

    func reconcileSettingsTab(betaUpdatesEnabled: Bool) {
        if !betaUpdatesEnabled && settingsTab == .labs { settingsTab = .general }
    }

    /// 한 단계 뒤로 — 계정 상세 → 목록 → 대시보드. 대시보드면 false(패널 닫기).
    @discardableResult
    func back() -> Bool {
        if accountDetailID != nil {
            accountDetailID = nil
            return true
        }
        guard screen != .dashboard else { return false }
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
        return true
    }

    func toggle(_ target: PopoverScreen) {
        withAnimation(Motion.modeSwitch) { screen = screen == target ? .dashboard : target }
    }

    func isShowingSlide(_ slide: Int) -> Bool {
        popoverShown && screenSlideID == slide
    }

    func openAccounts(_ accountID: String?) {
        accountDetailID = accountID
        if screen != .accounts {
            withAnimation(Motion.modeSwitch) { screen = .accounts }
        }
    }

    /// 카드 ID가 바뀌거나 저장 로그인이 사라져도 같은 등록 계정의 상세 유지 — 등록 삭제 시 목록 복귀.
    func reconcileAccountDetail(
        in registry: WidgetRegistry,
        previousProfileIDsByCard: [String: String],
        nextProfileIDsByCard: [String: String],
        registeredProfiles: [AccountProfile]? = nil
    ) {
        guard let cardID = accountDetailID else { return }
        guard
            let profileID = previousProfileIDsByCard[cardID]
                ?? AccountCardPresentationPlanner.snapshotProfileID(for: cardID, profiles: registeredProfiles ?? [])
        else {
            if registry.provider(id: cardID) == nil { accountDetailID = nil }
            return
        }
        if let registeredProfiles, !registeredProfiles.contains(where: { $0.id == profileID && !$0.isArchived }) {
            accountDetailID = nil
            return
        }
        if nextProfileIDsByCard[cardID] == profileID, registry.provider(id: cardID) != nil { return }
        let family = ProviderAccountID.family(of: cardID)
        let snapshotID = AccountUsageCardPlanner.cardID(family: family, profileID: profileID)
        accountDetailID = [snapshotID, family].first {
            nextProfileIDsByCard[$0] == profileID && registry.provider(id: $0) != nil
        }
        if accountDetailID == nil, registry.provider(id: family) != nil,
            AccountCardPresentationPlanner.snapshotProfileID(for: snapshotID, profiles: registeredProfiles ?? [])
                == profileID
        {
            accountDetailID = snapshotID
        }
    }

    func showDashboard(on tab: DashboardTab) {
        dashboardTab = tab
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
    }

    func show(dashboardTab: DashboardTab? = nil) {
        if let dashboardTab { self.dashboardTab = dashboardTab }
        popoverShown = true
    }

    /// 패널 닫힘 시 초기화 — 대시보드 탭 유지, 대시보드 화면·General 탭 복귀, 복사 알림 해제.
    func reset() {
        if screen != .dashboard { screen = .dashboard }
        settingsTab = .general
        shareNotice.clear()
    }
}
