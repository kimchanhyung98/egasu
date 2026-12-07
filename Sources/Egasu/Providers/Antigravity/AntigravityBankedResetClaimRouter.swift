import SwiftUI

/// Antigravity 카드마다 해당 provider의 인증·클라이언트로만 초기화권 사용.
@MainActor
final class AntigravityBankedResetClaimRouter {
    private var claimersByCard: [String: AntigravityBankedResetClaimer] = [:]
    private var activeRequestIDs: Set<String> = []
    private let refreshAfterClaim: (String) async -> Void

    init(providers: [AntigravityProvider], refreshAfterClaim: @escaping (String) async -> Void) {
        self.refreshAfterClaim = refreshAfterClaim
        reconfigure(providers: providers)
    }

    /// 현재 카탈로그로 교체 — 이탈한 카드는 사용 불가.
    func reconfigure(providers: [AntigravityProvider]) {
        claimersByCard = Dictionary(
            providers.map { provider in
                (
                    provider.provider.id,
                    AntigravityBankedResetClaimer(
                        usageClient: provider.usageClient,
                        discovery: provider.discovery,
                        authStore: provider.authStore
                    )
                )
            },
            uniquingKeysWith: { _, last in last }
        )
    }

    /// 표시한 응답의 출처로 고정한 사용 동작. 같은 요청 ID의 동시 실행은 거부.
    func claimAction(
        for cardID: String,
        state: AntigravityBankedResetState
    ) -> ((String, String) async -> ResetClaimOutcome)? {
        guard claimersByCard[cardID] != nil else { return nil }
        return { [weak self] resetID, requestID in
            guard let self, let claimer = self.claimersByCard[cardID],
                state.resets.contains(where: { $0.resetID == resetID && $0.claimable }),
                self.activeRequestIDs.insert(requestID).inserted
            else { return .failed }
            defer { self.activeRequestIDs.remove(requestID) }
            let outcome = await claimer.claim(resetID: resetID, requestID: requestID, origin: state.origin)
            if outcome == .success {
                let refreshAfterClaim = self.refreshAfterClaim
                Task { await refreshAfterClaim(cardID) }
            }
            return outcome
        }
    }
}

/// `nil`(미리보기·공유 렌더)이면 초기화권 상세는 읽기 전용.
private struct AntigravityBankedResetClaimRouterKey: EnvironmentKey {
    static let defaultValue: AntigravityBankedResetClaimRouter? = nil
}

extension EnvironmentValues {
    var antigravityBankedResetClaim: AntigravityBankedResetClaimRouter? {
        get { self[AntigravityBankedResetClaimRouterKey.self] }
        set { self[AntigravityBankedResetClaimRouterKey.self] = newValue }
    }
}
