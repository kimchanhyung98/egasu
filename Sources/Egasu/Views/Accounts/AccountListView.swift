import SwiftUI

/// 대시보드 계정 섹션별 목록 — 손잡이 드래그로 순서 변경, 행·화살표 클릭으로 상세 열기.
/// 드래그 중에는 시작 시점의 행 위치로 순서를 미리 보여 주고, 놓을 때 한 번만 저장.
struct AccountListView: View {
    @Environment(AppContainer.self) private var container
    @Environment(PopoverState.self) private var popover
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let rowFrames: [String: CGRect]

    @State private var activeAccountID: String?
    @State private var drag: DragPreview?
    @State private var listTop: CGFloat = 0
    @GestureState private var isDragging = false

    @MainActor
    struct DragPreview {
        let dragged: String
        let ids: [String]
        let frames: [String: CGRect]
        var startTop: CGFloat = 0
        private(set) var move: AccountCardMove?
        private(set) var isCancelled = false

        /// 미리보기로 움직인 행은 무시하고 목록 전체의 스크롤 거리만 반영.
        mutating func update(at location: CGPoint, listTop: CGFloat) -> Bool {
            let point = CGPoint(x: location.x, y: location.y + startTop - listTop)
            if frames[dragged]?.contains(point) == true { return hover(over: dragged) }
            guard let target = reorderTarget(at: point, in: frames, excluding: dragged, orderedIDs: ids) else {
                return false
            }
            return hover(over: target)
        }

        mutating func hover(over target: String) -> Bool {
            guard !isCancelled else { return false }
            let next = dragged == target ? nil : AccountCardMove(dragged: dragged, target: target)
            guard move != next else { return false }
            move = next
            return true
        }

        /// 원래 목록으로 돌아와도 이번 드래그는 다시 적용하지 않음.
        mutating func cancelIfChanged(_ currentIDs: [String]) {
            guard currentIDs != ids else { return }
            isCancelled = true
            move = nil
        }

        mutating func pendingMove(in currentIDs: [String]) -> AccountCardMove? {
            cancelIfChanged(currentIDs)
            return move
        }
    }

    var body: some View {
        let accounts = container.accountListAccounts()
        let displayed = previewAccounts(accounts)
        VStack(alignment: .leading, spacing: 0) {
            if accounts.isEmpty {
                ContentUnavailableView {
                    Label(L10n.accounts("No Accounts"), systemImage: "person.crop.circle")
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(displayed) { account in
                        row(account, in: accounts)
                    }
                }
                .cardSurface()
            }
            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Theme.notice)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(Motion.spring, value: displayed.map(\.id))
        .onGeometryChange(for: CGFloat.self) { [reorderSpaceName] proxy in
            proxy.frame(in: .named(reorderSpaceName)).minY
        } action: { top in
            listTop = top
            if let point = reorderLift?.location, drag?.update(at: point, listTop: top) == true {
                Haptics.snap()
            }
        }
        .onChange(of: accounts.map(\.id)) { _, ids in
            drag?.cancelIfChanged(ids)
            if drag?.isCancelled == true {
                activeAccountID = nil
                reorderLift = nil
            }
        }
        .onChange(of: isDragging) { _, dragging in
            // 드래그한 행이 사라지면 onEnded가 호출되지 않을 수 있음.
            if !dragging {
                drag = nil
                activeAccountID = nil
                reorderLift = nil
            }
        }
    }

    private func previewAccounts(_ accounts: [DashboardAccount]) -> [DashboardAccount] {
        guard let drag, drag.ids == accounts.map(\.id),
            let order = drag.move?.preview(in: drag.ids)
        else { return accounts }
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        return order.compactMap { byID[$0] }
    }

    /// 등록 계정 목록·순서를 읽지 못했을 때 — 저장값은 그대로 두고 알림.
    private var notice: String? {
        if container.accountProfiles.hasUnreadableRegistry {
            return UserFacingErrors.message(AccountProfileError.registryUnreadable)
        }
        return container.dataStore.accountReconciliationNotice ?? container.accountCardPresentation.errorMessage
    }

    @ViewBuilder
    private func row(_ account: DashboardAccount, in accounts: [DashboardAccount]) -> some View {
        let siblings = Self.familySiblings(of: account.id, among: accounts.map(\.id))
        let row = AccountListRow(
            account: account,
            isInUse: account.isInUse,
            grip: { ReorderGrip().highPriorityGesture(dragGesture(for: account, in: accounts)) },
            onOpen: { popover.accountDetailID = account.id }
        )
        .opacity(activeAccountID == account.id ? 0 : 1)
        .reorderFrame(id: account.id, in: .named(reorderSpaceName))
        if siblings.count > 1, let position = siblings.firstIndex(of: account.id) {
            row
                .accessibilityElement(children: .contain)
                .accessibilityLabel(account.fullName)
                .accessibilityValue(L10n.accounts("Position %lld of %lld", position + 1, siblings.count))
                .accessibilityActions {
                    if position > 0 {
                        Button(L10n.accounts("Move Up")) { move(account, onto: siblings[position - 1]) }
                    }
                    if position < siblings.count - 1 {
                        Button(L10n.accounts("Move Down")) { move(account, onto: siblings[position + 1]) }
                    }
                }
        } else {
            row
        }
    }

    /// VoiceOver 순서 변경 — 같은 프로바이더 계정 사이에서 한 칸 이동 후 새 위치 안내.
    private func move(_ account: DashboardAccount, onto target: String) {
        guard container.reorderAccountCard(.account(dragged: account.id, target: target)) else { return }
        let siblings = Self.familySiblings(of: account.id, among: container.accountListAccounts().map(\.id))
        guard let position = siblings.firstIndex(of: account.id) else { return }
        AccessibilityNotification.Announcement(
            L10n.accounts("Moved %@ to position %lld of %lld.", account.fullName, position + 1, siblings.count)
        ).post()
    }

    /// 같은 프로바이더 계정 카드 ID — 목록 순서 그대로.
    static func familySiblings(of cardID: String, among ids: [String]) -> [String] {
        let family = AppContainer.dashboardFamilyID(for: cardID)
        return ids.filter { AppContainer.dashboardFamilyID(for: $0) == family }
    }

    private func dragGesture(for account: DashboardAccount, in accounts: [DashboardAccount]) -> some Gesture {
        reorderDragGesture(
            id: account.id,
            coordinateSpaceName: reorderSpaceName,
            active: $activeAccountID,
            lift: $reorderLift,
            makeLift: { value in
                drag = DragPreview(dragged: account.id, ids: accounts.map(\.id), frames: rowFrames, startTop: listTop)
                let preview = AccountListRow(account: account, isInUse: account.isInUse, grip: { ReorderGrip() })
                    .liftedRowSurface()
                return ReorderLift.make(
                    id: account.id,
                    payload: .view(AnyView(preview)),
                    value: value,
                    frames: rowFrames
                )
            },
            shouldHandle: { drag?.isCancelled != true },
            update: { drag?.update(at: $0, listTop: listTop) ?? false },
            onEnded: { point in
                defer { drag = nil }
                _ = drag?.update(at: point, listTop: listTop)
                guard let move = drag?.pendingMove(in: container.accountListAccounts().map(\.id)) else { return }
                container.reorderAccountCard(move)
            }
        )
        .updating($isDragging) { _, dragging, _ in dragging = true }
    }
}

/// 계정 목록 행 — 손잡이·아이콘·프로바이더 이름·흐림 대상 계정명·상세 화살표.
struct AccountListRow<Grip: View>: View {
    let account: DashboardAccount
    var isInUse = false
    @ViewBuilder var grip: Grip
    var onOpen: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            grip

            HStack(spacing: 8) {
                ProviderIcon(source: account.provider.icon, inset: 0.04)
                    .frame(width: 18, height: 18)
                Text(account.providerName)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
                if let name = account.name {
                    Text(name)
                        .foregroundStyle(isInUse ? Theme.positive : AnyShapeStyle(.secondary))
                        .concealingAccountName()
                }
                Spacer(minLength: 0)
                if isInUse {
                    PlanBadge(plan: L10n.accounts("In Use"))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }

            Button(action: onOpen) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.accounts("Open %@", account.fullName))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PanelMetrics.controlRowPadding)
    }
}
