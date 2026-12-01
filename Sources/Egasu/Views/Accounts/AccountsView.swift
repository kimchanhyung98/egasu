import SwiftUI

/// Accounts 화면 — 계정 목록과 계정 상세를 이동 방향에 맞춰 수평 전환.
/// 라우트는 `PopoverState.accountDetailID` — 패널 닫힘 초기화·Esc 처리와 같은 상태 공유.
struct AccountsView: View {
    @Environment(AppContainer.self) private var container
    @Environment(PopoverState.self) private var popover
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let pageAnimation: Animation?
    let accountDetailID: String?

    @State private var rowFrames: [String: CGRect] = [:]

    private var isClaudeAccountContext: Bool {
        guard let id = accountDetailID else { return true }
        return ProviderAccountID.family(of: id) == "claude"
    }

    private struct ReconciliationRequest: Equatable {
        let authenticationRevision: Int
        let isSwitching: Bool
    }

    var body: some View {
        PopoverScrollView {
            VStack(alignment: .leading, spacing: PanelMetrics.sectionSpacing) {
                if container.layout.hasUnreadableAccountRemapJournal {
                    ProblemCard(
                        message: L10n.accounts(
                            "Moving layout settings between accounts is paused because the saved recovery record could not be read. The original data is preserved. For help, choose Report an Issue… in Options."
                        )
                    )
                }
                if isClaudeAccountContext, accountDetailID != "claude",
                    let failure = container.dataStore.claudeReconciliationFailure
                {
                    ProblemCard(message: failure.localizedMessage)
                }
                if isClaudeAccountContext, let issue = container.claudeShellMigrationIssue {
                    ProblemCard(message: L10n.accounts("Claude login migration paused. %@", issue.localized))
                }
                content
                    .animation(pageAnimation, value: accountDetailID)
            }
            .padding(.horizontal, PanelMetrics.margin)
            .padding(.top, 7)
            .padding(.bottom, accountDetailID == nil ? 0 : PanelMetrics.margin)
            .frame(maxWidth: .infinity)
        }
        .onPreferenceChange(ReorderFramePreferenceKey.self) { rowFrames = $0 }
        .sheet(isPresented: Bindable(popover).isAddingAccount) {
            AddAccountSheet()
        }
        .onAppear {
            // 다른 창의 설정 변경을 반영하도록 화면을 열 때마다 등록 계정 다시 읽기.
            container.accountProfiles.reloadFromDefaults()
            container.refreshAccountCatalog()
        }
        .task(
            id: ReconciliationRequest(
                authenticationRevision: container.accountProfiles.authenticationRevision,
                isSwitching: container.accountSwitch.isSwitching
            )
        ) {
            guard !container.accountSwitch.isSwitching else { return }
            await container.reconcileExternalClaudeAuthenticationAndRefreshCatalog()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let id = accountDetailID {
            AccountDetailView(
                accountID: id,
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift,
                rowFrames: rowFrames
            )
            .transition(.move(edge: .trailing))
        } else {
            AccountListView(
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift,
                rowFrames: rowFrames
            )
            .transition(.move(edge: .leading))
        }
    }
}
