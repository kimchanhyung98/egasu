import XCTest
import os

@testable import Egasu

@MainActor
final class AccountExternalLoginCommitTests: XCTestCase {
    private func sharedAuth(_ fixture: AccountSwitchRecoveryFixture) -> ClaudeAuthStore {
        ClaudeAuthStore(
            environment: FakeEnvironment(),
            files: FakeFiles([:]),
            keychain: fixture.keychain,
            allowsDesktopFallback: false,
            pinsSharedHome: true,
            sharedLoginHome: fixture.root
        )
    }

    func testRejectedUsageAfterClaudeRotationSyncsWithoutAnotherAccountRefresh() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let auth = sharedAuth(fixture)
        fixture.keychain.currentUserValues[fixture.baseService] = try ClaudeAccountLoginCredentials.replacingLogin(
            in: #"{"mcpOAuth":{"fixture":true}}"#,
            with: fixture.entryA.credential
        )
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/api/oauth/profile":
                let profile = #"{"account":{"uuid":"acct-a"},"organization":{"uuid":"org-a"}}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(profile.utf8))
            case "/v1/oauth/token":
                let tokens = #"{"access_token":"rotated-access-a","refresh_token":"rotated-refresh-a"}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(tokens.utf8))
            default:
                XCTAssertEqual(request.url.path, "/api/oauth/usage")
                return HTTPResponse(statusCode: 403, headers: [:], body: Data())
            }
        }
        let provider = ClaudeProvider(
            authStore: auth,
            usageClient: ClaudeUsageClient(httpClient: http),
            usageStateStore: ClaudeUsageStateStore(directory: fixture.root.appendingPathComponent("usage"))
        )
        let load = auth.loadCredentialSet()
        var state = try XCTUnwrap(load.candidates.first)
        var generation = load.generation
        var rejectedGrant: ClaudeUsageStateStore.AuthenticationFailure?
        do {
            _ = try await provider.fetchLiveUsage(
                state: &state,
                credentialGeneration: &generation,
                rejectedGrant: &rejectedGrant,
                requestedAt: Date()
            )
            XCTFail("Expected the repeated HTTP 403 to remain visible")
        } catch {
            XCTAssertEqual(error as? ClaudeAuthError, .tokenExpired)
        }
        XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/oauth/token" }.count, 1)
        let rotated = try XCTUnwrap(fixture.switcher.readSharedAuthentication(family: "claude"))
        XCTAssertNotEqual(rotated, fixture.entryA)
        let result = try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(
            in: fixture.store
        )
        XCTAssertEqual(result, .updated(profileID: fixture.a.id))
        XCTAssertEqual(try fixture.switcher.loadSnapshot(for: fixture.a), rotated)
        let home = try fixture.workspace.directory(family: "claude", profileID: fixture.a.id)
        XCTAssertEqual(try fixture.switcher.readAuthentication(family: "claude", home: home.path), rotated)
        XCTAssertEqual(fixture.store.authenticationRevision, 1)
        XCTAssertNil(fixture.store.authenticationRevisionsByProfileID[fixture.a.id])
        let next = try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(in: fixture.store)
        XCTAssertEqual(next, .unchanged)
    }

    func testExternalLoginReplacingRotatedRefreshTokenStillRefreshesSameAccount() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let auth = sharedAuth(fixture)
        let load = auth.loadCredentialSet()
        var state = try XCTUnwrap(load.candidates.first)
        state.oauth.accessToken = "rotated-access-a"
        XCTAssertTrue(try auth.save(state, ifUnchanged: load.generation))

        let external = AccountSwitchRecoveryFixture.entry("a", token: "rotated-access-a")
        fixture.keychain.currentUserValues[fixture.baseService] = external.credential
        let result = try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(
            in: fixture.store
        )

        XCTAssertEqual(result, .updated(profileID: fixture.a.id))
        XCTAssertEqual(try fixture.switcher.loadSnapshot(for: fixture.a), external)
        XCTAssertEqual(fixture.store.authenticationRevisionsByProfileID[fixture.a.id], 1)
        XCTAssertNil(fixture.store.authenticationRevisionsByProfileID[fixture.b.id])
    }

    func testFailedRotationWriteDoesNotSuppressExternalClaudeLogin() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let auth = sharedAuth(fixture)
        let load = auth.loadCredentialSet()
        var state = try XCTUnwrap(load.candidates.first)
        state.oauth.accessToken = "rotated-access-a"
        state.oauth.refreshToken = "refresh-rotated-access-a"
        fixture.keychain.beforeWrite = { _, _ in throw SwitchRecoveryKeychain.Failure.injected }
        XCTAssertThrowsError(try auth.save(state, ifUnchanged: load.generation))
        fixture.keychain.beforeWrite = nil
        fixture.keychain.currentUserValues[fixture.baseService] =
            AccountSwitchRecoveryFixture.entry("a", token: "rotated-access-a").credential

        let result = try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(
            in: fixture.store
        )

        XCTAssertEqual(result, .updated(profileID: fixture.a.id))
        XCTAssertEqual(fixture.store.authenticationRevisionsByProfileID[fixture.a.id], 1)
    }

    func testManualReconciliationKeepsKeychainWritesAndApprovalReadsOffMain() async throws {
        for persistsSelection in [true, false] {
            let fixture = try AccountSwitchRecoveryFixture(test: self, synchronize: { persistsSelection })
            let rotated = AccountSwitchRecoveryFixture.entry("a", token: "rotated-access-a")
            fixture.keychain.currentUserValues[fixture.baseService] = rotated.credential
            fixture.keychain.beforeRead = { _ in XCTAssertFalse(Thread.isMainThread) }
            fixture.keychain.beforeWrite = { _, _ in XCTAssertFalse(Thread.isMainThread) }

            let result = await ProviderRefreshContext.$isManual.withValue(true) {
                await claudeReconciliationResult(fixture.importer, in: fixture.store)
            }
            fixture.keychain.beforeRead = nil
            fixture.keychain.beforeWrite = nil
            if persistsSelection {
                XCTAssertEqual(try result.get(), .updated(profileID: fixture.a.id))
            } else {
                XCTAssertThrowsError(try result.get()) {
                    XCTAssertEqual($0 as? AccountCredentialSwitcher.Error, .selectionSaveFailed)
                }
            }
            XCTAssertEqual(
                try fixture.switcher.loadSnapshot(for: fixture.a),
                persistsSelection ? rotated : fixture.entryA
            )
            XCTAssertNil(try fixture.store.pendingIdentityReplacement())
        }
    }

    func testIncompleteWorkspaceRollbackKeepsVaultGenerationForRecovery() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self, synchronize: { false })
        let replacement = AccountSwitchRecoveryFixture.entry("a", token: "rotated-access-a")
        fixture.keychain.currentUserValues[fixture.baseService] = replacement.credential
        let workspace = try fixture.workspace.directory(family: "claude", profileID: fixture.a.id)
        let service = ClaudeAuthStore.scopedKeychainServiceName(
            forConfigDirLiteral: workspace.path,
            environment: FakeEnvironment()
        )
        fixture.keychain.beforeWrite = { key, value in
            if key == service, ClaudeAuthStore.parseCredentials(value)?.claudeAiOauth?.accessToken == "token-a" {
                throw SwitchRecoveryKeychain.Failure.injected
            }
        }

        let result = await claudeReconciliationResult(fixture.importer, in: fixture.store)

        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? AccountCredentialSwitcher.Error, .selectionSaveFailed)
        }
        XCTAssertEqual(try fixture.switcher.loadSnapshot(for: fixture.a), replacement)
        XCTAssertNotNil(try fixture.store.pendingIdentityReplacement())
        fixture.keychain.beforeWrite = nil
        XCTAssertTrue(try fixture.importer.recoverInterruptedIdentityReplacement(in: fixture.store))
        XCTAssertNil(try fixture.store.pendingIdentityReplacement())
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), replacement)
        XCTAssertEqual(fixture.keychain.currentUserValues[service], replacement.credential)
        XCTAssertEqual(
            try String(contentsOf: workspace.appendingPathComponent(".credentials.json"), encoding: .utf8),
            replacement.credential
        )
    }

    func testExternalLoginChangedAtSelectionCommitDoesNotSelectStaleAccount() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        let external = AccountSwitchRecoveryFixture.entry("c")
        let keychain = fixture.keychain
        let base = fixture.baseService
        let state = fixture.root.appendingPathComponent(".claude.json")
        let account = try XCTUnwrap(external.claudeOAuthAccount)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let started = expectation(description: "final shared credential read")
        let gate = SwitchRecoveryReadGate(started: started)
        keychain.beforeRead = { service in
            guard service == base else { return }
            XCTAssertFalse(Thread.isMainThread)
            // 계정 검증 세 번과 적용 전 확인을 마친 뒤 선택 확정 직전의 조회를 대기.
            let finalRead = reads.withLock {
                $0 += 1
                return $0 == 5
            }
            if finalRead { try gate.pauseOnce() }
        }
        defer { gate.release() }
        let task = Task { await claudeReconciliationResult(fixture.importer, in: fixture.store) }
        await fulfillment(of: [started], timeout: 3)
        keychain.currentUserValues[base] = external.credential
        try Data(#"{"oauthAccount":\#(account)}"#.utf8).write(to: state)
        gate.release()
        let result = await task.value
        keychain.beforeRead = nil

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? ClaudeAuthError, .credentialsChanged) }
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), external)
        try fixture.assertSavedAccountsUnchanged()
    }

    func testSelectionChangedDuringFinalSwitchRecoveryReadKeepsJournal() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let other = try fixture.store.add(family: "claude", label: "other", identityKey: "acct-c|org-c")
        let record = try fixture.stageIntent()
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        let started = expectation(description: "final switch recovery read")
        let gate = SwitchRecoveryReadGate(started: started)
        let base = fixture.baseService
        let reads = OSAllocatedUnfairLock(initialState: 0)
        fixture.keychain.beforeRead = { service in
            guard service == base else { return }
            XCTAssertFalse(Thread.isMainThread)
            let finalRead = reads.withLock {
                $0 += 1
                return $0 == 2
            }
            if finalRead { try gate.pauseOnce() }
        }
        defer { gate.release() }
        let task = Task { try await fixture.selectionSwitcher.recoverInterruptedSwitchAfterStartup(in: fixture.store) }
        await fulfillment(of: [started], timeout: 3)
        fixture.store.setPreferred(family: "claude", profileID: other.id)
        gate.release()
        do {
            _ = try await task.value
            XCTFail("Selection changed during the final recovery read")
        } catch {
            XCTAssertEqual(error as? AccountIdentityReplacementError, .pendingTransaction)
        }
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), other.id)
        XCTAssertEqual(try fixture.journal.load(), record)
    }

    func testSelectionChangedDuringWorkspaceUpdateKeepsNewSelectionAndRestoresSnapshot() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let rotated = AccountSwitchRecoveryFixture.entry("a", token: "rotated-access-a")
        fixture.keychain.currentUserValues[fixture.baseService] = rotated.credential
        let started = expectation(description: "writing profile workspace credential")
        let gate = SwitchRecoveryReadGate(started: started)
        let directory = try fixture.workspace.directory(family: "claude", profileID: fixture.a.id)
        let workspaceService = ClaudeAuthStore.scopedKeychainServiceName(
            forConfigDirLiteral: directory.path,
            environment: FakeEnvironment()
        )
        fixture.keychain.beforeWrite = { service, _ in
            if service == workspaceService { try gate.pauseOnce() }
        }
        defer { gate.release() }
        let task = Task {
            try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(in: fixture.store)
        }
        await fulfillment(of: [started], timeout: 3)
        fixture.store.setPreferred(family: "claude", profileID: fixture.b.id)
        gate.release()

        do {
            _ = try await task.value
            XCTFail("The selection changed while saving credentials")
        } catch {
            XCTAssertEqual(error as? ClaudeAuthError, .credentialsChanged)
        }
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertEqual(try fixture.switcher.loadSnapshot(for: fixture.a), fixture.entryA)
        XCTAssertNil(try fixture.store.pendingIdentityReplacement())
    }
}
