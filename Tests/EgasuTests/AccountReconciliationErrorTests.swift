import XCTest

@testable import Egasu

@MainActor
final class AccountReconciliationErrorTests: XCTestCase {
    func testUnreadableJournalDuringCodexRetryKeepsFailureOnCodex() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let profiles = AccountProfilesStore(defaults: fixture.defaults)
        let bytes = Data("unreadable journal".utf8)
        fixture.defaults.set(bytes, forKey: AccountProfilesStore.identityReplacementKey)
        let claudeFailure = ProviderRefreshFailure(message: "Earlier Claude issue")
        AppContainer.applyExternalClaudeReconciliationError(
            claudeFailure,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )
        let previousCodexFailure = ProviderRefreshFailure(message: "Earlier Codex issue")
        AppContainer.applyExternalClaudeReconciliationError(
            previousCodexFailure,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation,
            family: "codex"
        )
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(fixture.suite)
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let importer = AccountCredentialImporter(
            keychain: FakeKeychain(),
            environment: FakeEnvironment(),
            homeDirectory: home,
            workspace: AccountSignInWorkspace(baseDirectory: home),
            httpClient: http
        )
        do {
            _ = try await importer.reconcileCodexIdentityReplacementAfterStartup(in: profiles)
            XCTFail("Expected unreadable recovery journal")
        } catch AccountIdentityReplacementError.invalidTransaction {
            let error = AccountIdentityReplacementError.invalidTransaction
            let journal = Result { try profiles.pendingIdentityReplacement() }
            let family = try XCTUnwrap(
                AppContainer.reconciliationFamily(
                    for: error,
                    codexRecoveryOnly: true,
                    in: profiles,
                    journal: journal
                )
            )
            let failure = AppContainer.externalClaudeReconciliationFailure(for: error, family: family)
            AppContainer.applyExternalClaudeReconciliationError(
                failure,
                to: fixture.store,
                accountSwitch: fixture.coordinator,
                startedAt: fixture.coordinator.generation,
                family: family
            )
            XCTAssertEqual(family, "codex")
            XCTAssertEqual(fixture.store.refreshResults["codex"]?.failure, failure)
            XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure, claudeFailure)
            XCTAssertNil(
                AppContainer.reconciliationFamily(
                    for: error,
                    codexRecoveryOnly: false,
                    in: profiles,
                    journal: journal
                )
            )
        }
        XCTAssertEqual(fixture.defaults.data(forKey: AccountProfilesStore.identityReplacementKey), bytes)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testCombinedRecoveryKeepsExistingFailuresWhileJournalIsUnreadable() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let profiles = AccountProfilesStore(defaults: fixture.defaults)
        let bytes = Data("unreadable journal".utf8)
        fixture.defaults.set(bytes, forKey: AccountProfilesStore.identityReplacementKey)
        let claude = ProviderRefreshFailure(message: "Claude failed")
        let codex = ProviderRefreshFailure(message: "Codex failed")
        let generation = fixture.coordinator.generation
        for (family, failure) in [("claude", claude), ("codex", codex)] {
            AppContainer.applyExternalClaudeReconciliationError(
                failure,
                to: fixture.store,
                accountSwitch: fixture.coordinator,
                startedAt: generation,
                family: family
            )
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(fixture.suite)
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 503, headers: [:], body: Data()))
        let importer = AccountCredentialImporter(
            keychain: FakeKeychain(),
            environment: FakeEnvironment(),
            homeDirectory: home,
            workspace: AccountSignInWorkspace(baseDirectory: home),
            httpClient: http
        )
        do {
            _ = try await importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(in: profiles)
            XCTFail("Expected unreadable recovery journal")
        } catch AccountIdentityReplacementError.invalidTransaction {
            AppContainer.publishAccountReconciliation(
                .failure(AccountIdentityReplacementError.invalidTransaction),
                codexRecoveryOnly: false,
                in: profiles,
                to: fixture.store,
                accountSwitch: fixture.coordinator,
                startedAt: generation
            )
        }
        XCTAssertEqual(fixture.store.refreshResults["codex"]?.failure, codex)
        XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure, claude)
        XCTAssertEqual(fixture.defaults.data(forKey: AccountProfilesStore.identityReplacementKey), bytes)
        let notice = UserFacingErrors.message(AccountIdentityReplacementError.invalidTransaction)
        XCTAssertEqual(fixture.store.accountReconciliationNotice, notice)
        fixture.defaults.removeObject(forKey: AccountProfilesStore.identityReplacementKey)
        AppContainer.publishAccountReconciliation(
            .success(false),
            codexRecoveryOnly: false,
            in: profiles,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: generation - 1
        )
        XCTAssertEqual(fixture.store.accountReconciliationNotice, notice)
        AppContainer.publishAccountReconciliation(
            .success(false),
            codexRecoveryOnly: false,
            in: profiles,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: generation
        )
        XCTAssertNil(fixture.store.accountReconciliationNotice)
        XCTAssertNil(fixture.store.refreshResults["codex"]?.failure)
        XCTAssertNil(fixture.store.refreshResults["claude"]?.failure)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testDeferredCodexRetryKeepsFailureUntilRecordIsGone() async throws {
        for codexOnly in [true, false] {
            let keychain = ReplacementWriteKeychain()
            let recovery = try CodexReSignInRecoveryTests.Fixture(keychain: keychain)
            defer { recovery.cleanUp() }
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            try recovery.prepareInterruptedSignIn(replacementWasSaved: true, shared: recovery.previous)
            let journal = try XCTUnwrap(recovery.store.pendingIdentityReplacement())
            let failure = ProviderRefreshFailure(message: "Previous Codex failure")
            fixture.store.setAccountReconciliationFailure(failure, for: "codex")
            let reading = expectation(description: "Reading the saved snapshot")
            let resume = DispatchSemaphore(value: 0)
            keychain.onRead = { _ in
                reading.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            let claudeFailure = ProviderRefreshFailure(message: "Previous Claude failure")
            fixture.store.setAccountReconciliationFailure(claudeFailure, for: "claude")
            let retry = Task {
                if codexOnly {
                    return try await recovery.importer.reconcileCodexIdentityReplacementAfterStartup(in: recovery.store)
                }
                return try await recovery.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(
                    in: recovery.store
                )
            }
            await fulfillment(of: [reading], timeout: 3)
            do {
                defer { resume.signal() }
                try recovery.store.rename(profileID: recovery.profile.id, to: "Renamed")
            }
            let result = try await retry.value
            XCTAssertEqual(result, .unchanged)
            XCTAssertEqual(try recovery.store.pendingIdentityReplacement(), journal)
            func publish() {
                AppContainer.publishAccountReconciliation(
                    .success(false),
                    codexRecoveryOnly: codexOnly,
                    in: recovery.store,
                    to: fixture.store,
                    accountSwitch: fixture.coordinator,
                    startedAt: fixture.coordinator.generation
                )
            }
            publish()
            XCTAssertEqual(fixture.store.codexReconciliationFailure, failure)
            XCTAssertEqual(fixture.store.claudeReconciliationFailure, claudeFailure)
            try recovery.store.cancelIdentityReplacement(journal)
            let claude = try recovery.store.add(family: "claude", label: "Claude", identityKey: "claude|org")
            let next = try recovery.store.beginIdentityReplacement(
                profileID: claude.id,
                with: claude.identityKey,
                replacesSharedAuthentication: false
            )
            if codexOnly {
                publish()
                XCTAssertNil(fixture.store.codexReconciliationFailure)
            }
            try recovery.store.cancelIdentityReplacement(next)
            publish()
            XCTAssertNil(fixture.store.codexReconciliationFailure)
        }
    }

    func testPostRecoveryJournalReadFailureShowsAccountsNotice() async throws {
        for updated in [false, true] {
            let keychain = ReplacementWriteKeychain()
            let fixture = try CodexReSignInRecoveryTests.Fixture(keychain: keychain)
            defer { fixture.cleanUp() }
            try fixture.prepareInterruptedSignIn(replacementWasSaved: true, shared: fixture.previous)
            let presentation = try Fixture()
            defer { presentation.cleanUp() }
            let dataStore = presentation.store
            let coordinator = presentation.coordinator
            let bytes = Data("unreadable".utf8)
            func damageJournal() { fixture.defaults.set(bytes, forKey: AccountProfilesStore.identityReplacementKey) }
            let started = expectation(description: "Loading a saved snapshot")
            let resume = DispatchSemaphore(value: 0)
            if !updated {
                keychain.onRead = { _ in
                    started.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                }
            } else {
                started.fulfill()
            }
            let work = Task {
                await AppContainer.reconcileAndRefreshAccountCatalog(
                    in: fixture.store,
                    reconcile: {
                        do {
                            let value = try await fixture.importer
                                .reconcileSelectedClaudeSharedAuthenticationAfterStartup(
                                    in: fixture.store
                                )
                            return .success(value == .updated(profileID: fixture.profile.id))
                        } catch {
                            return .failure(error)
                        }
                    },
                    refreshCatalog: { if updated { damageJournal() } }
                )
            }
            await fulfillment(of: [started], timeout: 3)
            if !updated {
                defer { resume.signal() }
                try fixture.store.rename(profileID: fixture.profile.id, to: "Renamed")
                damageJournal()
            }
            let result = await work.value
            XCTAssertEqual(try result?.get(), updated)
            let recovered = try XCTUnwrap(result)
            func publish() {
                AppContainer.publishAccountReconciliation(
                    recovered,
                    codexRecoveryOnly: false,
                    in: fixture.store,
                    to: dataStore,
                    accountSwitch: coordinator,
                    startedAt: coordinator.generation
                )
            }
            publish()
            XCTAssertEqual(fixture.defaults.data(forKey: AccountProfilesStore.identityReplacementKey), bytes)
            XCTAssertNil(dataStore.codexReconciliationFailure)
            XCTAssertNil(dataStore.claudeReconciliationFailure)
            XCTAssertEqual(
                dataStore.accountReconciliationNotice,
                UserFacingErrors.message(AccountIdentityReplacementError.invalidTransaction)
            )
            let priorFailure = ProviderRefreshFailure(message: "Previous failure")
            dataStore.setAccountReconciliationFailure(priorFailure, for: "claude")
            dataStore.setAccountReconciliationFailure(priorFailure, for: "codex")
            publish()
            XCTAssertEqual(dataStore.claudeReconciliationFailure, priorFailure)
            XCTAssertEqual(dataStore.codexReconciliationFailure, priorFailure)
        }
    }

    func testCodexRecoveryConflictUsesItsOwnErrorPresentation() {
        let failure = AppContainer.externalClaudeReconciliationFailure(for: CodexAuthError.credentialsChanged)

        XCTAssertEqual(failure.presentation, UserFacingErrors.presentation(CodexAuthError.credentialsChanged))
        XCTAssertFalse(failure.message.contains("Claude"))
    }

    func testCodexRecoveryFailureSurvivesQuotaRefreshAndOnlyClearsItsOwnFamily() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let claude = ProviderRefreshFailure(message: "Claude recovery is pending.")
        AppContainer.applyExternalClaudeReconciliationError(
            claude,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )
        let failure = AppContainer.externalClaudeReconciliationFailure(for: CodexAuthError.credentialsChanged)
        AppContainer.applyExternalClaudeReconciliationError(
            failure,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation,
            family: "codex"
        )
        var observedQuota = false
        fixture.store.onFreshSnapshot = { _, _, _ in observedQuota = true }

        _ = await fixture.store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(fixture.store.refreshResults["codex"]?.failure, failure)
        XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure, claude)
        XCTAssertFalse(observedQuota)
        XCTAssertNotNil(fixture.store.localSnapshots["codex"])

        AppContainer.applyExternalClaudeReconciliationError(
            nil,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation,
            family: "codex"
        )

        XCTAssertNil(fixture.store.errorMessage(for: "codex"))
        XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure, claude)
    }

    func testCodexRecoveryKeychainFailureOffersRetryOnCodexInsteadOfClaude() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let failure = AppContainer.externalClaudeReconciliationFailure(
            for: KeychainError.readFailed("Fixture rejection"),
            family: "codex"
        )
        AppContainer.applyExternalClaudeReconciliationError(
            failure,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation,
            family: "codex"
        )

        XCTAssertTrue(fixture.store.needsKeychainApproval("codex"))
        XCTAssertFalse(fixture.store.needsKeychainApproval("claude"))
        XCTAssertFalse(failure.message.contains("Claude"))
    }

    func testClaudeKeychainReconciliationFailureOffersPriorityRetryAfterUsageRefresh() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let error = KeychainError.readFailed("Fixture Keychain rejection")
        AppContainer.applyExternalClaudeReconciliationError(
            AppContainer.externalClaudeReconciliationFailure(for: error),
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )
        var observedQuota = false
        fixture.store.onFreshSnapshot = { _, _, _ in observedQuota = true }
        _ = await fixture.store.refresh(providerID: "claude", force: true)

        XCTAssertTrue(fixture.store.needsKeychainApproval("claude"))
        XCTAssertNotNil(fixture.store.localSnapshots["claude"])
        XCTAssertFalse(observedQuota)
        let provider = Runtime().provider
        let account = DashboardAccount(provider: provider, providerName: "Claude", name: nil, lines: [])
        L10n.withLanguage(.korean) {
            let board = fixture.store.priorityBoard(accounts: [account], pinned: [], now: Date())
            XCTAssertEqual(board.notices.map(\.account.id), ["claude"])
            XCTAssertTrue(board.notices.first?.message.contains("키체인") == true)
        }
    }

    func testCurrentReconciliationErrorIsPublishedAndSuccessfulReconciliationClearsIt() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        var invalidations: [Set<String>] = []
        fixture.store.onQuotaInvalidated = { invalidations.append($0 ?? []) }

        AppContainer.applyExternalClaudeReconciliationError(
            ProviderRefreshFailure(message: "Sign-in update failed."),
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )

        XCTAssertEqual(fixture.store.errorMessage(for: "claude"), "Sign-in update failed.")
        XCTAssertEqual(
            fixture.store.refreshResults["claude"],
            .failed(ProviderRefreshFailure(message: "Sign-in update failed."))
        )
        XCTAssertEqual(invalidations, [Set(["claude"])])

        AppContainer.applyExternalClaudeReconciliationError(
            nil,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )

        XCTAssertNil(fixture.store.errorMessage(for: "claude"))
        XCTAssertEqual(invalidations.count, 1)
    }

    func testReconciliationFailureTranslatesOnlyItsDisplayedMessage() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let raw =
            "egasu couldn't update the selected Claude sign-in. The saved account was left unchanged. Check the app log and try again."
        let failure = AppContainer.externalClaudeReconciliationFailure(
            for: AccountIdentityReplacementError.invalidTransaction
        )
        XCTAssertEqual(failure.message, raw)
        AppContainer.applyExternalClaudeReconciliationError(
            failure,
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )

        XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure?.message, raw)
        XCTAssertEqual(
            L10n.withLanguage(.korean) { fixture.store.headerNotice(for: "claude") },
            "선택한 Claude 계정의 로그인을 업데이트하지 못했습니다. 저장된 계정은 변경하지 않았습니다. 앱 로그를 확인한 후 다시 시도하세요."
        )
    }

    func testConcurrentCLILoginChangeAsksForRefreshInsteadOfSigningInAgain() {
        let failure = AppContainer.externalClaudeReconciliationFailure(for: ClaudeAuthError.credentialsChanged)
        XCTAssertEqual(failure.message, "Claude login changed during refresh. Refresh again.")
        for language in [LanguageSetting.english, .korean, .japanese] {
            L10n.withLanguage(language) {
                XCTAssertEqual(
                    failure.localizedMessage,
                    UserFacingErrors.message(ClaudeAuthError.credentialsChanged)
                )
            }
        }
    }

    func testAuthenticationConflictsAndSwitchRecoveryFailuresKeepActionableDashboardErrorPresentation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let errors: [any Error] = [
            ClaudeAuthError.rotationInProgress,
            AccountCredentialSwitcher.Error.switchRecoveryRequired,
            AccountCredentialSwitcher.Error.selectionSaveFailed,
            AccountCredentialSwitcher.Error.conflictingClaudeAuthentication,
        ]
        for error in errors {
            let failure = AppContainer.externalClaudeReconciliationFailure(for: error)
            AppContainer.applyExternalClaudeReconciliationError(
                failure,
                to: fixture.store,
                accountSwitch: fixture.coordinator,
                startedAt: fixture.coordinator.generation
            )

            XCTAssertEqual(fixture.store.refreshResults["claude"]?.failure?.message, error.localizedDescription)
            for language in [LanguageSetting.english, .korean, .japanese] {
                L10n.withLanguage(language) {
                    XCTAssertEqual(fixture.store.headerNotice(for: "claude"), UserFacingErrors.message(error))
                }
            }
        }
    }

    func testReconciliationErrorCannotOverwriteStateWhileSwitchIsReserved() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.store.setExternalProviderError("Current account failure.", for: "claude")
        var invalidations: [Set<String>] = []
        fixture.store.onQuotaInvalidated = { invalidations.append($0 ?? []) }
        let previousGeneration = fixture.coordinator.generation
        let task = try XCTUnwrap(
            fixture.coordinator.start(
                profileID: "target",
                waitForRefreshes: {},
                operation: {},
                onFailure: { XCTFail("Unexpected switch failure: \($0)") }
            )
        )
        XCTAssertTrue(fixture.coordinator.isSwitching)

        for generation in [previousGeneration, fixture.coordinator.generation] {
            AppContainer.applyExternalClaudeReconciliationError(
                ProviderRefreshFailure(message: "Pre-switch failure."),
                to: fixture.store,
                accountSwitch: fixture.coordinator,
                startedAt: generation
            )
        }

        XCTAssertEqual(fixture.store.errorMessage(for: "claude"), "Current account failure.")
        XCTAssertTrue(invalidations.isEmpty)
        await task.value
    }

    func testCompletedSwitchDiscardsOldErrorButAcceptsNewRefreshError() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let previousGeneration = fixture.coordinator.generation
        let task = try XCTUnwrap(
            fixture.coordinator.start(
                profileID: "target",
                waitForRefreshes: {},
                operation: { _ = await fixture.store.refresh(providerID: "claude", force: true) },
                onFailure: { XCTFail("Unexpected switch failure: \($0)") }
            )
        )
        await task.value
        XCTAssertFalse(fixture.coordinator.isSwitching)
        XCTAssertEqual(fixture.store.refreshResults["claude"], .succeeded)
        let snapshot = try XCTUnwrap(fixture.store.localSnapshots["claude"])
        var invalidations: [Set<String>] = []
        fixture.store.onQuotaInvalidated = { invalidations.append($0 ?? []) }

        AppContainer.applyExternalClaudeReconciliationError(
            ProviderRefreshFailure(message: "Pre-switch failure."),
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: previousGeneration
        )

        XCTAssertNil(fixture.store.errorMessage(for: "claude"))
        XCTAssertEqual(fixture.store.refreshResults["claude"], .succeeded)
        XCTAssertEqual(fixture.store.localSnapshots["claude"], snapshot)
        XCTAssertTrue(invalidations.isEmpty)

        AppContainer.applyExternalClaudeReconciliationError(
            ProviderRefreshFailure(message: "New sign-in failure."),
            to: fixture.store,
            accountSwitch: fixture.coordinator,
            startedAt: fixture.coordinator.generation
        )

        XCTAssertEqual(fixture.store.errorMessage(for: "claude"), "New sign-in failure.")
        XCTAssertEqual(fixture.store.localSnapshots["claude"], snapshot)
        XCTAssertEqual(invalidations, [Set(["claude"])])
    }

    @MainActor
    private struct Fixture {
        let suite = "EgasuTests.AccountReconciliationError.\(UUID().uuidString)"
        let defaults: UserDefaults
        let store: WidgetDataStore
        let coordinator = AccountSwitchCoordinator()

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let runtime = Runtime()
            let codex = Runtime(id: "codex")
            store = WidgetDataStore(
                registry: .from([runtime, codex]),
                providers: [runtime, codex],
                cache: ProviderSnapshotCache(userDefaults: defaults),
                defaults: defaults,
                providerIdentityKeys: ["claude": "account", "codex": "codex-account"]
            )
        }

        func cleanUp() { defaults.removePersistentDomain(forName: suite) }
    }

    private final class Runtime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor] = []

        init(id: String = "claude") {
            provider = Provider(id: id, displayName: id.capitalized, icon: .providerMark(id))
        }

        func hasLocalCredentials() async -> Bool { true }
        func refresh() async -> ProviderSnapshot {
            ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: [])
        }
    }
}
