import SwiftUI

/// Antigravity 카드마다 해당 provider의 인증·클라이언트로만 초기화권 사용.
@MainActor
final class AntigravityBankedResetClaimRouter {
    private struct ResetKey: Hashable {
        let cardID: String
        let resetID: String
    }

    private var claimersByCard: [String: AntigravityBankedResetClaimer] = [:]
    /// 초기화권마다 요청 ID 하나 — 실패 후에는 팝오버를 다시 열어도 같은 ID로 재시도.
    private var requestIDs: [ResetKey: String] = [:]
    private var activeResets: Set<ResetKey> = []
    private let refreshAfterClaim: (String) async -> Void
    private let makeRequestID: () -> String

    init(
        providers: [AntigravityProvider],
        refreshAfterClaim: @escaping (String) async -> Void,
        makeRequestID: @escaping () -> String = { UUID().uuidString }
    ) {
        self.refreshAfterClaim = refreshAfterClaim
        self.makeRequestID = makeRequestID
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

    /// 표시한 응답의 출처로 고정한 사용 동작. 같은 초기화권의 동시 실행은 거부.
    func claimAction(
        for cardID: String,
        state: AntigravityBankedResetState
    ) -> ((String) async -> ResetClaimOutcome)? {
        guard claimersByCard[cardID] != nil else { return nil }
        return { [weak self] resetID in
            let key = ResetKey(cardID: cardID, resetID: resetID)
            guard let self, let claimer = self.claimersByCard[cardID],
                state.resets.contains(where: { $0.resetID == resetID && $0.claimable }),
                self.activeResets.insert(key).inserted
            else { return .failed }
            defer { self.activeResets.remove(key) }
            let requestID = self.requestIDs[key] ?? self.makeRequestID()
            self.requestIDs[key] = requestID
            let outcome = await claimer.claim(resetID: resetID, requestID: requestID, origin: state.origin)
            // 실패는 서버 처리 여부를 알 수 없어 ID 유지. 확정된 결과 뒤에만 다음 사용용 새 ID 발급.
            if outcome != .failed { self.requestIDs[key] = nil }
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
