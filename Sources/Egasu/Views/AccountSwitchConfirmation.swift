import SwiftUI

extension View {
    func accountSwitchConfirmation(
        selection: Binding<AccountProfile?>,
        onError: @escaping (AccountActionAlert?) -> Void,
        localStates: [String: AccountSignInProbe.State] = [:],
        allowsRecoveryRetry: Bool = false,
        validateTarget: ((AccountCredentialVault.Entry) throws -> Void)? = nil,
        validateDeparture: ((String?) throws -> Void)? = nil
    ) -> some View {
        modifier(
            AccountSwitchConfirmation(
                selection: selection,
                onError: onError,
                localStates: localStates,
                allowsRecoveryRetry: allowsRecoveryRetry,
                validateTarget: validateTarget,
                validateDeparture: validateDeparture
            )
        )
    }
}

private struct AccountSwitchConfirmation: ViewModifier {
    @Environment(AppContainer.self) private var container
    @Environment(\.concealsAccountNames) private var concealsAccountNames
    @Binding var selection: AccountProfile?
    let onError: (AccountActionAlert?) -> Void
    let localStates: [String: AccountSignInProbe.State]
    let allowsRecoveryRetry: Bool
    let validateTarget: ((AccountCredentialVault.Entry) throws -> Void)?
    let validateDeparture: ((String?) throws -> Void)?

    private var store: AccountProfilesStore { container.accountProfiles }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { selection != nil },
            set: { if !$0 { selection = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                L10n.accounts("Switch Account?"),
                isPresented: isPresented,
                titleVisibility: .visible,
                presenting: selection
            ) { profile in
                Button(L10n.accounts("Use %@: %@", profile.family.capitalized, displayName(for: profile))) {
                    switchTo(profile)
                }
                .disabled(container.accountSwitch.isSwitching || container.popover.signingInAgainAccountID != nil)
                Button(L10n.accounts("Cancel"), role: .cancel) {}
            } message: { profile in
                if profile.family == "codex" {
                    Text(
                        L10n.accounts(
                            "New Codex sessions will use %@ by default. In ~/.codex/config.toml, egasu will change auto or keyring to file for credential storage. Project and terminal settings can override this.",
                            displayName(for: profile)
                        )
                    )
                } else {
                    Text(
                        L10n.accounts(
                            "New %@ sessions using the default sign-in will use %@. Your settings, memory, and sessions stay in place. Custom terminal authentication settings still apply.",
                            profile.family,
                            displayName(for: profile)
                        )
                    )
                }
            }
    }

    private func displayName(for profile: AccountProfile) -> String {
        AccountNamePrivacy.displayName(
            profile.label,
            email: container.accountLoginEmail(for: profile),
            conceals: concealsAccountNames
        )
    }

    /// 진행 중인 조회가 끝난 뒤 전환 조건을 다시 확인하고, 전환 결과를 현재 카탈로그에 반영.
    private func switchTo(_ profile: AccountProfile) {
        guard !container.accountSwitch.isSwitching, container.popover.signingInAgainAccountID == nil else { return }
        let authenticationRevision = store.authenticationRevision
        let pendingReplacement = try? store.pendingIdentityReplacement()
        let hasCodexRecovery =
            profile.family == "codex"
            && pendingReplacement.flatMap { store.profile(id: $0.profileID)?.family } == "codex"
        let providerIDs = AccountSwitchCoordinator.providerIDs(
            to: profile,
            from: store.preferredProfile(family: profile.family)
        )
        container.accountSwitch.start(
            profileID: profile.id,
            waitForRefreshes: { await container.waitForAccountSwitchWork(providerIDs: providerIDs) },
            operation: {
                let switcher = AccountSelectionSwitcher()
                let status = container.accountStatus(for: profile, localState: localStates[profile.id])
                // 복구 재시도만 로그인 상태 제한의 예외로 허용 — 추천 계정의 검증 조건은 우회하지 않음.
                let isRecoveryRetry =
                    try allowsRecoveryRetry && validateTarget == nil && validateDeparture == nil
                    && switcher.hasPendingSwitch(for: profile, in: store)
                guard status.canSwitch || isRecoveryRetry else {
                    onError(
                        .signInRequired(
                            profile,
                            detail: status.message,
                            concealedDetail: container.signInReasonWithoutAccountDetails(for: profile)
                        )
                    )
                    let category: ErrorCategory =
                        if case .sessionExpired = status { .authExpired } else { .notLoggedIn }
                    AppDiagnostics.record(
                        .accountSwitch,
                        result: .failure,
                        category: category,
                        providerID: profile.family,
                        localContext: "Account switch requires sign-in; account switch not applied"
                    )
                    return
                }
                try await switcher.switchAuthentication(
                    to: profile,
                    in: store,
                    validateTarget: validateTarget,
                    validateDeparture: validateDeparture
                )
                let refreshes = container.refreshAccountCatalog()
                await container.refreshSharedRuntime(afterSwitchingTo: profile)
                for (providerID, refresh) in refreshes where providerIDs.contains(providerID) { await refresh.value }
                onError(nil)
                AppDiagnostics.record(.accountSwitch, result: .success, providerID: profile.family)
            },
            onFailure: { switchError in
                // 복구 도중 인증이 바뀔 수 있으므로 전환 실패에도 카드의 계정 연결을 다시 구성.
                if profile.family == "codex", hasCodexRecovery || store.authenticationRevision != authenticationRevision
                {
                    container.refreshAccountCatalog()
                }
                AppDiagnostics.failure(.accountSwitch, error: switchError, providerID: profile.family)
                if switchError is AccountSwitchRecommendation.NoLongerAvailable {
                    onError(.recommendationChanged)
                    return
                }
                onError(.switchFailed(profile, email: container.accountLoginEmail(for: profile), error: switchError))
            }
        )
    }
}
