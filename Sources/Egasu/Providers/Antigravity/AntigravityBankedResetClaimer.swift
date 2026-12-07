import Foundation

/// 표시한 요약의 출처 하나로만 초기화권 사용.
/// 사용 직전에 같은 출처에서 요약을 다시 받아 대상이 그대로 있고 사용 가능한지 확인 — 계정이 바뀌면 대상이 없어 중단.
struct AntigravityBankedResetClaimer: Sendable {
    let usageClient: AntigravityUsageClient
    let discovery: LanguageServerDiscovery
    let authStore: AntigravityAuthStore

    /// 같은 `requestID`로만 재시도 — 서버가 중복 요청을 한 번으로 처리하도록 유지.
    func claim(resetID: String, requestID: String, origin: AntigravityBankedResetOrigin) async -> ResetClaimOutcome {
        let outcome: ResetClaimOutcome
        switch origin {
        case .languageServer(let source):
            outcome = await claimViaLanguageServer(source, resetID: resetID, requestID: requestID)
        case .cloudCode(let base):
            outcome = await claimViaCloudCode(base: base, resetID: resetID, requestID: requestID)
        }
        AppDiagnostics.record(
            .resetClaim,
            result: outcome == .failed ? .failure : .success,
            category: outcome == .success ? nil : (outcome == .failed ? .other : .notAvailable),
            providerID: "antigravity"
        )
        return outcome
    }

    /// 재조회한 목록으로 판정 — nil이면 사용 요청 진행.
    static func precheck(_ resets: [AntigravityBankedReset]?, resetID: String) -> ResetClaimOutcome? {
        // proto3 JSON은 빈 목록을 생략 — 키가 없으면 남은 초기화권 없음.
        guard let reset = resets?.first(where: { $0.resetID == resetID }) else { return .noCredit }
        if reset.claimable { return nil }
        return reset.ineligibleReason == .usageBelowThreshold ? .nothingToReset : .noCredit
    }

    // MARK: - Language server

    private func claimViaLanguageServer(
        _ source: AntigravityLanguageServerSource,
        resetID: String,
        requestID: String
    ) async -> ResetClaimOutcome {
        let discovery = self.discovery
        let options = source.options
        guard let discovered = await loadOffMainActor({ discovery.discover(options) }) else {
            AppLog.warn(
                LogTag.plugin("antigravity"),
                "banked reset claim stopped: language server is no longer running"
            )
            return .failed
        }
        for endpoint in AntigravityUsageClient.lsEndpoints(discovered) {
            guard
                let summary = await usageClient.callLS(
                    scheme: endpoint.scheme,
                    port: endpoint.port,
                    csrf: discovered.csrf,
                    method: "RetrieveUserQuotaSummary"
                ),
                (200..<300).contains(summary.statusCode),
                AntigravityUsageMapper.parseQuotaSummary(summary.body, logWarnings: false) != nil
            else { continue }
            if let outcome = Self.precheck(AntigravityBankedResetParser.parse(summary.body), resetID: resetID) {
                return outcome
            }
            // 확인한 endpoint에만 요청. 실패해도 다른 endpoint로 넘기지 않음.
            guard
                let response = await usageClient.claimBankedResetLS(
                    scheme: endpoint.scheme,
                    port: endpoint.port,
                    csrf: discovered.csrf,
                    resetID: resetID,
                    requestID: requestID
                )
            else { return .failed }
            guard (200..<300).contains(response.statusCode) else {
                AppLog.warn(LogTag.plugin("antigravity"), "ClaimBankedQuotaReset HTTP \(response.statusCode)")
                return .failed
            }
            return .success
        }
        AppLog.warn(LogTag.plugin("antigravity"), "banked reset claim stopped: quota summary unavailable")
        return .failed
    }

    // MARK: - Cloud Code

    private func claimViaCloudCode(base: String, resetID: String, requestID: String) async -> ResetClaimOutcome {
        let authStore = self.authStore
        guard let keychainToken = try? await loadOffMainActor({ try authStore.loadKeychainToken() }) else {
            AppLog.warn(LogTag.plugin("antigravity"), "banked reset claim stopped: Antigravity sign-in unavailable")
            return .failed
        }
        var tokens: [String] = []
        if let access = keychainToken.accessToken, authStore.isUsable(expiry: keychainToken.expiry) {
            tokens.append(access)
        }
        if let cached = await loadOffMainActor({ authStore.loadCachedToken(matching: keychainToken) }),
            !tokens.contains(cached)
        {
            tokens.append(cached)
        }
        for token in tokens {
            if let outcome = await attempt(base: base, token: token, resetID: resetID, requestID: requestID) {
                return outcome
            }
        }
        // 모든 토큰이 거부되었거나 없을 때만 갱신. 거부된 요청은 실행되지 않으므로 같은 요청 ID로 재시도 가능.
        guard let refreshToken = keychainToken.refreshToken,
            case .refreshed(let accessToken, let expiresIn) = await usageClient.refreshGoogleToken(refreshToken)
        else {
            AppLog.warn(LogTag.plugin("antigravity"), "banked reset claim stopped: credentials were rejected")
            return .failed
        }
        await loadOffMainActor {
            authStore.cacheToken(accessToken, expiresIn: expiresIn, sourceRefreshToken: refreshToken)
        }
        return await attempt(base: base, token: accessToken, resetID: resetID, requestID: requestID) ?? .failed
    }

    /// nil은 요약 조회가 인증 오류로 거부됨 — 사용 요청은 보내지 않은 상태.
    private func attempt(base: String, token: String, resetID: String, requestID: String) async -> ResetClaimOutcome? {
        switch await usageClient.cloudCode(
            base: base,
            path: AntigravityUsageClient.quotaSummaryPath,
            token: token,
            payload: Data("{}".utf8)
        ) {
        case .authFailed:
            return nil
        case .unavailable:
            return .failed
        case .ok(let body):
            guard AntigravityUsageMapper.parseQuotaSummary(body, logWarnings: false) != nil else { return .failed }
            if let outcome = Self.precheck(AntigravityBankedResetParser.parse(body), resetID: resetID) {
                return outcome
            }
            let payload = AntigravityUsageClient.bankedResetClaimBody(resetID: resetID, requestID: requestID)
            switch await usageClient.cloudCode(
                base: base,
                path: AntigravityUsageClient.claimBankedResetPath,
                token: token,
                payload: payload
            ) {
            case .ok: return .success
            case .authFailed, .unavailable: return .failed
            }
        }
    }
}
