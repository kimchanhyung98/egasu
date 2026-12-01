import Foundation

extension AccountCredentialImporter {
    /// 완료된 로그인 작업 공간의 인증으로 해당 계정명의 provider binding 교체.
    /// stable profile id·label·선택 상태 유지. 활성 profile이면 Shared Runtime Home도 같은 트랜잭션에서 갱신.
    @discardableResult
    func completeReSignIn(
        profileID: String,
        in store: AccountProfilesStore,
        isActive: Bool,
        signInAttemptID: String? = nil,
        expectedIdentityKey: String? = nil
    ) throws -> AccountProfile {
        if store.profile(id: profileID)?.family == "claude", try switcher.switchJournal.load() != nil {
            throw AccountIdentityReplacementError.pendingTransaction
        }
        _ = try recoverInterruptedIdentityReplacement(in: store, allowInteraction: true)
        guard let profile = store.profile(id: profileID) else {
            throw AccountProfileError.profileNotFound(profileID)
        }
        let loginLock =
            isActive && profile.family == "claude"
            ? try ClaudeLegacyShellMigration.acquireSharedLoginLock(home: switcher.homeDirectory) : nil
        defer { withExtendedLifetime(loginLock) {} }
        if loginLock != nil {
            try store.checkPendingPeerClaudeLoginChanges(
                home: switcher.homeDirectory,
                ownJournal: switcher.switchJournal
            )
        }
        AccountCredentialMutationLock.acquire(family: profile.family)
        defer { AccountCredentialMutationLock.release(family: profile.family) }
        if profile.family == "claude" { try AccountCredentialMutationLock.requireIdleClaudeRotation() }
        guard
            let credential = try readWorkspaceCredential(
                family: profile.family,
                profileID: profile.id,
                attemptID: signInAttemptID
            )
        else {
            throw ImportError.noSignIn(family: profile.family)
        }

        if let expectedIdentityKey,
            profile.identityKey != expectedIdentityKey || credential.identityKey != expectedIdentityKey
        {
            throw ImportError.differentAccount
        }

        let previousSnapshot = try switcher.loadSnapshot(for: profile, allowInteraction: true)
        if let expectedIdentityKey, profile.family == "codex" {
            guard let previousSnapshot,
                let previousAuth = CodexAuthStore.parseAuth(previousSnapshot.credential),
                DefaultAccountObserver.codexIdentity(for: previousAuth)?.identityKey == expectedIdentityKey,
                let newAuth = CodexAuthStore.parseAuth(credential.entry.credential),
                let sameUser = Self.codexReSignInUsersMatch(previousAuth, newAuth)
            else { throw ImportError.reSignInIdentityUnavailable }
            guard sameUser else { throw ImportError.differentAccount }
        }
        let isolatedCodexAttempt: (id: String, previousWorkspaceAuth: String?)?
        if profile.family == "codex", let signInAttemptID {
            let path = try codexWorkspaceAuthPath(profileID: profile.id)
            isolatedCodexAttempt = (signInAttemptID, try LocalTextFileAccessor().readTextIfPresent(path))
        } else {
            isolatedCodexAttempt = nil
        }
        let previousClaudeLogin = isActive && profile.family == "claude" ? try switcher.sharedClaudeLogin() : nil
        let claudeState = previousClaudeLogin?.state
        let previousShared =
            isActive && profile.family == "codex" ? try readSharedCodexReplacementState() : nil
        let generation = try claudeState.map {
            try AccountIdentityReplacement.ClaudeGeneration(
                state: $0,
                previousSnapshot: previousSnapshot,
                replacement: credential.entry
            )
        }
        let transaction = try store.beginIdentityReplacement(
            profileID: profile.id,
            with: credential.identityKey,
            replacesSharedAuthentication: isActive,
            claudeGeneration: generation,
            codexGeneration: isActive && profile.family == "codex"
                ? .init(
                    sharedHome: switcher.sharedHomePath(family: "codex"),
                    previousShared: previousShared,
                    previousSnapshot: previousSnapshot,
                    replacement: credential.entry
                ) : nil
        )
        do {
            try switcher.saveSnapshot(credential.entry, for: profile)
            if signInAttemptID != nil {
                try switcher.writeWorkspaceAuthentication(credential.entry, for: profile)
            }
            if isActive {
                try applySharedSignIn(
                    credential.entry,
                    for: profile,
                    transaction: transaction,
                    expectedClaudeState: claudeState
                )
            }
            let updated = try store.commitIdentityReplacement(transaction)
            AppLog.info(
                .auth,
                "account re-sign-in saved \(profile.family) identity_changed=\(profile.identityKey != credential.identityKey)"
            )
            return updated
        } catch {
            let restored = rollbackCredentialTransaction(
                profile: profile,
                previousSnapshot: previousSnapshot,
                previousShared: previousShared,
                previousClaudeLogin: previousClaudeLogin,
                transaction: transaction,
                isolatedCodexAttempt: isolatedCodexAttempt,
                context: "account re-sign-in"
            )
            if restored {
                cleanup(family: profile.family, context: "clear restored sign-in journal") {
                    try store.cancelIdentityReplacement(transaction)
                }
            }
            throw error
        }
    }

    /// 워크스페이스 ID는 여러 사용자가 공유. 두 로그인에서 확인할 수 있는 가장 강한 사용자 식별자를 비교.
    private static func codexReSignInUsersMatch(_ previous: CodexAuth, _ replacement: CodexAuth) -> Bool? {
        for auth in [previous, replacement] {
            let payloads = [auth.tokens?.idToken, auth.tokens?.accessToken]
                .compactMap { $0.flatMap(ProviderParse.jwtPayload) }
            let users = payloads.flatMap { payload -> [String] in
                let claims = payload["https://api.openai.com/auth"] as? [String: Any]
                return [claims?["chatgpt_user_id"], claims?["user_id"]].compactMap {
                    ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                }
            }
            let subjects = payloads.compactMap {
                ($0["sub"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
            guard Set(users).count <= 1, Set(subjects).count <= 1 else { return false }
        }
        func userID(_ auth: CodexAuth) -> String? {
            for token in [auth.tokens?.idToken, auth.tokens?.accessToken] {
                let claims = token.flatMap(ProviderParse.jwtPayload)?["https://api.openai.com/auth"] as? [String: Any]
                if let id = (claims?["chatgpt_user_id"] as? String ?? claims?["user_id"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                {
                    return id
                }
            }
            return nil
        }

        if let previousID = userID(previous), let replacementID = userID(replacement) {
            return previousID == replacementID
        }
        if let previousKey = CodexWeeklyTimerIdentity.accountKey(for: previous),
            let replacementKey = CodexWeeklyTimerIdentity.accountKey(for: replacement)
        {
            return previousKey == replacementKey
        }
        guard
            let previousEmail = DefaultAccountObserver.codexIdentity(for: previous)?.label?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            let replacementEmail = DefaultAccountObserver.codexIdentity(for: replacement)?.label?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        else { return nil }
        return previousEmail.caseInsensitiveCompare(replacementEmail) == .orderedSame
    }

    /// 중단된 identity 교체 journal을 snapshot 기준으로 완결하거나 쓰기 전 상태로 폐기.
    @discardableResult
    func recoverInterruptedIdentityReplacement(
        in store: AccountProfilesStore,
        allowInteraction: Bool = false
    ) throws -> Bool {
        guard let transaction = try store.pendingIdentityReplacement() else { return false }
        guard let profile = store.profile(id: transaction.profileID) else {
            try store.cancelIdentityReplacement(transaction)
            return false
        }
        let validatesShared = profile.family == "claude" && transaction.replacesSharedAuthentication
        let loginLock =
            validatesShared ? try ClaudeLegacyShellMigration.acquireSharedLoginLock(home: switcher.homeDirectory) : nil
        defer { withExtendedLifetime(loginLock) {} }
        if loginLock != nil {
            try store.checkPendingPeerClaudeLoginChanges(
                home: switcher.homeDirectory,
                ownJournal: switcher.switchJournal
            )
        }
        AccountCredentialMutationLock.acquire(family: profile.family)
        defer { AccountCredentialMutationLock.release(family: profile.family) }
        if profile.family == "claude" { try AccountCredentialMutationLock.requireIdleClaudeRotation() }
        let savedSnapshot = try switcher.loadSnapshot(for: profile, allowInteraction: allowInteraction)
        return try finishInterruptedIdentityReplacement(
            transaction,
            profile: profile,
            savedSnapshot: savedSnapshot,
            in: store,
            allowInteraction: allowInteraction
        )
    }

    /// 승인 가능한 Keychain 작업은 백그라운드에서 수행하고 같은 세대에서만 복구 기록 확정.
    func recoverStartupIdentityReplacement(
        _ transaction: AccountIdentityReplacement,
        for profile: AccountProfile,
        in store: AccountProfilesStore,
        allowInteraction: Bool
    ) async throws -> Bool {
        let revision = store.authenticationRevision
        let preferred = store.preferredProfileID(family: profile.family)
        let familyRevision = AccountCredentialMutationLock.revision(for: profile.family)
        func registryMatches() throws -> Bool {
            guard !Task.isCancelled, !store.hasUnreadableRegistry, store.profile(id: profile.id) == profile,
                store.authenticationRevision == revision, try store.pendingIdentityReplacement() == transaction
            else { return false }
            if profile.family == "claude" {
                return try store.preferredProfileID(family: profile.family) == preferred
                    && switcher.switchJournal.load() == nil
            }
            return true
        }
        let savedSnapshot = try await loadOffMainActor { [switcher] in
            try switcher.loadSnapshot(for: profile, allowInteraction: allowInteraction)
        }
        guard try registryMatches() else { return false }
        if profile.family == "codex" {
            return try AccountCredentialMutationLock.withUnchangedRevision(familyRevision) {
                _ = try finishInterruptedIdentityReplacement(
                    transaction,
                    profile: profile,
                    savedSnapshot: savedSnapshot,
                    in: store,
                    allowInteraction: allowInteraction
                )
            }
        }
        let validatesShared = transaction.replacesSharedAuthentication
        let loginLock =
            validatesShared ? try ClaudeLegacyShellMigration.acquireSharedLoginLock(home: switcher.homeDirectory) : nil
        defer { withExtendedLifetime(loginLock) {} }
        if loginLock != nil {
            try store.checkPendingPeerClaudeLoginChanges(
                home: switcher.homeDirectory,
                ownJournal: switcher.switchJournal
            )
        }
        try AccountCredentialMutationLock.beginClaudeSwitch()
        defer { AccountCredentialMutationLock.endClaudeSwitch() }
        typealias Recovery = (hasReplacement: Bool, revision: UInt64, shared: AccountSwitchJournal.SharedState?)
        let recovery = try await loadOffMainActor { () -> Recovery? in
            var result: Recovery?
            _ = try AccountCredentialMutationLock.withUnchangedRevision(familyRevision, family: profile.family) {
                let hasReplacement = try applyInterruptedCredentialFiles(
                    transaction,
                    profile: profile,
                    savedSnapshot: savedSnapshot,
                    allowInteraction: allowInteraction
                )
                let shared =
                    validatesShared && hasReplacement
                    ? try switcher.readClaudeSwitchState(allowInteraction: allowInteraction) : nil
                if let shared, let generation = transaction.claudeGeneration,
                    !generation.matchesReplacement(shared, identity: transaction.replacementIdentityKey)
                {
                    throw ClaudeAuthError.credentialsChanged
                }
                result = (hasReplacement, AccountCredentialMutationLock.revision(for: profile.family), shared)
            }
            return result
        }
        guard let recovery else { return false }
        if let shared = recovery.shared {
            let current = try await loadOffMainActor { [switcher] in
                try switcher.readClaudeSwitchState(allowInteraction: false)
            }
            guard current == shared else { throw ClaudeAuthError.credentialsChanged }
        }
        guard try registryMatches() else { return false }
        guard
            try AccountCredentialMutationLock.withUnchangedRevision(
                recovery.revision,
                family: profile.family,
                {
                    try finishIdentityReplacementRecord(
                        transaction,
                        profile: profile,
                        hasReplacement: recovery.hasReplacement,
                        in: store
                    )
                }
            )
        else { return false }
        return true
    }

    func finishInterruptedIdentityReplacement(
        _ transaction: AccountIdentityReplacement,
        profile: AccountProfile,
        savedSnapshot: AccountCredentialVault.Entry?,
        in store: AccountProfilesStore,
        allowInteraction: Bool
    ) throws -> Bool {
        let hasReplacement = try applyInterruptedCredentialFiles(
            transaction,
            profile: profile,
            savedSnapshot: savedSnapshot,
            allowInteraction: allowInteraction
        )
        try finishIdentityReplacementRecord(transaction, profile: profile, hasReplacement: hasReplacement, in: store)
        return hasReplacement
    }

    func finishIdentityReplacementRecord(
        _ transaction: AccountIdentityReplacement,
        profile: AccountProfile,
        hasReplacement: Bool,
        in store: AccountProfilesStore
    ) throws {
        if hasReplacement {
            _ = try store.commitIdentityReplacement(transaction)
            AppLog.info(.auth, "recovered an interrupted account identity replacement")
        } else {
            if profile.identityKey != transaction.previousIdentityKey {
                _ = try store.replaceIdentity(profileID: profile.id, with: transaction.previousIdentityKey)
            }
            try store.cancelIdentityReplacement(transaction)
        }
    }

    nonisolated func applyInterruptedCredentialFiles(
        _ transaction: AccountIdentityReplacement,
        profile: AccountProfile,
        savedSnapshot: AccountCredentialVault.Entry?,
        allowInteraction: Bool
    ) throws -> Bool {
        let activeClaude = transaction.replacesSharedAuthentication && profile.family == "claude"
        let state = activeClaude ? try switcher.readClaudeSwitchState(allowInteraction: allowInteraction) : nil
        let targetSaved: Bool
        var sharedMatchesSnapshot = false
        let savedIdentity = savedSnapshot.flatMap { switcher.identity(of: $0, family: profile.family)?.identityKey }
        if profile.family == "codex", transaction.replacesSharedAuthentication {
            let recovery = try codexReplacementRecovery(transaction, savedSnapshot: savedSnapshot)
            targetSaved = recovery.targetSaved
            sharedMatchesSnapshot = recovery.sharedNeedsNoWrite
        } else if let state {
            let savedFingerprint = try savedSnapshot.map(AccountIdentityReplacement.ClaudeGeneration.fingerprint)
            if let savedFingerprint, let savedIdentity {
                sharedMatchesSnapshot = state.matches(
                    credentialFingerprint: savedFingerprint,
                    identity: savedIdentity,
                    requiresAllSources: true
                )
            }
            if let generation = transaction.claudeGeneration {
                targetSaved =
                    savedIdentity == transaction.replacementIdentityKey
                    && savedFingerprint == generation.replacementCredentialFingerprint
                let prior = try state.fingerprint() == generation.previousStateFingerprint
                // 중단 지점이 계정 정보 교체 직후라면 이전 토큰과 새 계정 정보가 함께 남음.
                let staged =
                    state.accounts == [savedSnapshot?.claudeOAuthAccount]
                    && state.credentials[0].map(AccountSwitchJournal.fingerprint)
                        == generation.previousCredentialFingerprint
                guard state.sourceID == generation.sourceID else { throw ClaudeAuthError.credentialsChanged }
                if targetSaved {
                    guard prior || sharedMatchesSnapshot || staged else { throw ClaudeAuthError.credentialsChanged }
                } else {
                    guard prior, savedFingerprint == generation.previousSnapshotFingerprint,
                        savedSnapshot == nil || savedIdentity == transaction.previousIdentityKey
                    else { throw ClaudeAuthError.credentialsChanged }
                }
            } else {
                // 이전 기록에는 출처·세대 지문이 없어 공유 인증과 저장본이 같은 경우만 마무리.
                guard sharedMatchesSnapshot else { throw ClaudeAuthError.credentialsChanged }
                targetSaved = savedIdentity == transaction.replacementIdentityKey
            }
        } else if let generation = transaction.externalClaudeGeneration {
            let fingerprint = try savedSnapshot.map(AccountIdentityReplacement.ExternalClaudeGeneration.fingerprint)
            if fingerprint == generation.previousSnapshotFingerprint {
                return false
            }
            // 이미 검증한 보관함 저장만 완료. 이후의 CLI 로그인은 다음 관찰에서 별도 반영.
            guard fingerprint == generation.replacementSnapshotFingerprint,
                savedIdentity == transaction.replacementIdentityKey
            else { throw ClaudeAuthError.credentialsChanged }
            targetSaved = true
        } else {
            targetSaved = savedIdentity == transaction.replacementIdentityKey
        }

        guard targetSaved, let snapshot = savedSnapshot else {
            if transaction.replacesSharedAuthentication, let savedSnapshot {
                if !activeClaude, !sharedMatchesSnapshot {
                    _ = try codexReplacementRecovery(transaction, savedSnapshot: savedSnapshot)
                    try switcher.applySharedAuthentication(savedSnapshot, family: profile.family)
                }
                try switcher.writeWorkspaceAuthentication(
                    savedSnapshot,
                    for: profile,
                    allowInteraction: allowInteraction
                )
            }
            return false
        }

        try switcher.writeWorkspaceAuthentication(snapshot, for: profile, allowInteraction: allowInteraction)
        if transaction.replacesSharedAuthentication, !sharedMatchesSnapshot {
            try applySharedSignIn(
                snapshot,
                for: profile,
                transaction: transaction,
                expectedClaudeState: state,
                allowInteraction: allowInteraction
            )
        } else if let state, try switcher.readClaudeSwitchState(allowInteraction: allowInteraction) != state {
            throw ClaudeAuthError.credentialsChanged
        }
        return true
    }

    nonisolated private func applySharedSignIn(
        _ entry: AccountCredentialVault.Entry,
        for profile: AccountProfile,
        transaction: AccountIdentityReplacement,
        expectedClaudeState: AccountSwitchJournal.SharedState?,
        allowInteraction: Bool = true
    ) throws {
        if let generation = transaction.codexGeneration {
            try validateSharedCodexReplacement(generation, replacement: entry)
        }
        try switcher.applySharedAuthentication(
            entry,
            family: profile.family,
            expectedClaudeState: expectedClaudeState,
            allowInteraction: allowInteraction
        )
        if transaction.codexGeneration != nil {
            guard
                try readSharedCodexReplacementState().map(AccountIdentityReplacement.CodexGeneration.fingerprint)
                    == AccountIdentityReplacement.CodexGeneration.fingerprint(entry)
            else { throw CodexAuthError.credentialsChanged }
        } else if let generation = transaction.claudeGeneration {
            guard
                generation.matchesReplacement(
                    try switcher.readClaudeSwitchState(allowInteraction: allowInteraction),
                    identity: transaction.replacementIdentityKey
                )
            else { throw ClaudeAuthError.credentialsChanged }
        } else {
            guard let applied = try switcher.readSharedAuthentication(family: profile.family),
                switcher.identity(of: applied, family: profile.family)?.identityKey
                    == transaction.replacementIdentityKey
            else { throw ImportError.verificationFailed(family: profile.family) }
        }
    }

    @discardableResult
    nonisolated func rollbackCredentialTransaction(
        profile: AccountProfile,
        previousSnapshot: AccountCredentialVault.Entry?,
        previousShared: AccountCredentialVault.Entry? = nil,
        previousClaudeLogin: AccountCredentialSwitcher.SharedClaudeLogin? = nil,
        transaction: AccountIdentityReplacement? = nil,
        allowInteraction: Bool = true,
        isolatedCodexAttempt: (id: String, previousWorkspaceAuth: String?)? = nil,
        context: String
    ) -> Bool {
        var restored = true
        if let transaction, transaction.replacesSharedAuthentication {
            do {
                if let generation = transaction.claudeGeneration {
                    let current = try switcher.readClaudeSwitchState(allowInteraction: allowInteraction)
                    if try current.fingerprint() != generation.previousStateFingerprint {
                        guard let previousClaudeLogin,
                            generation.matchesReplacement(current, identity: transaction.replacementIdentityKey)
                        else { throw ClaudeAuthError.credentialsChanged }
                        try switcher.rollbackSharedClaudeLogin(to: previousClaudeLogin, replacing: current)
                    }
                } else if let generation = transaction.codexGeneration {
                    try rollbackSharedCodexReplacement(generation, previousShared: previousShared)
                } else if let previousShared {
                    try switcher.applySharedAuthentication(previousShared, family: profile.family)
                } else {
                    throw AccountIdentityReplacementError.invalidTransaction
                }
            } catch {
                AppDiagnostics.failure(
                    .accountRollback,
                    error: error,
                    providerID: profile.family,
                    localContext: "\(context): restore shared login"
                )
                // 다른 CLI 세대가 관찰되면 다시 시도할 수 있도록 교체 저장본과 기록 보존.
                if transaction.claudeGeneration != nil || transaction.codexGeneration != nil { return false }
                restored = false
            }
        }
        if let previousSnapshot {
            do {
                if isolatedCodexAttempt == nil {
                    try switcher.writeWorkspaceAuthentication(
                        previousSnapshot,
                        for: profile,
                        allowInteraction: allowInteraction
                    )
                }
                // 복구 기록은 보관함으로 적용 여부를 판단. 작업 공간까지 복구한 뒤 보관함을 되돌림.
                try switcher.saveSnapshot(previousSnapshot, for: profile)
            } catch {
                restored = false
                AppDiagnostics.failure(
                    .accountRollback,
                    error: error,
                    providerID: profile.family,
                    localContext: "\(context): restore saved login"
                )
            }
        } else {
            do {
                if isolatedCodexAttempt == nil {
                    try removeSignInWorkspace(family: profile.family, profileID: profile.id)
                }
                try AccountCredentialVault(keychain: keychain).delete(profile: profile)
            } catch {
                restored = false
                AppDiagnostics.failure(
                    .accountRollback,
                    error: error,
                    providerID: profile.family,
                    localContext: "\(context): remove staged login"
                )
            }
        }
        if let isolatedCodexAttempt {
            do {
                try restoreCodexWorkspace(
                    profileID: profile.id,
                    attemptID: isolatedCodexAttempt.id,
                    previousAuthentication: isolatedCodexAttempt.previousWorkspaceAuth
                )
            } catch {
                restored = false
                AppDiagnostics.failure(
                    .accountRollback,
                    error: error,
                    providerID: profile.family,
                    localContext: "\(context): restore Codex sign-in workspace"
                )
            }
        }
        return restored
    }
}
