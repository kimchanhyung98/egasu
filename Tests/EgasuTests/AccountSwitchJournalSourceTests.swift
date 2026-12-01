import XCTest
import os

@testable import Egasu

@MainActor
final class AccountSwitchJournalSourceTests: XCTestCase {
    func testAppliedObservationBlocksRotationUntilSelectionIsSaved() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let base = fixture.baseService
        let keychain = fixture.keychain
        let target = fixture.entryB.credential
        let blocked = OSAllocatedUnfairLock(initialState: false)
        keychain.beforeRead = { service in
            guard !Thread.isMainThread, service == base, keychain.currentUserValues[base] == target else { return }
            do {
                try AccountCredentialMutationLock.beginClaudeRotation {}
                AccountCredentialMutationLock.endClaudeRotation()
            } catch {
                blocked.withLock { $0 = error as? ClaudeAuthError == .credentialsChanged }
            }
        }
        defer { keychain.beforeRead = nil }

        try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)

        XCTAssertTrue(blocked.withLock { $0 })
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
        try AccountCredentialMutationLock.beginClaudeRotation {}
        AccountCredentialMutationLock.endClaudeRotation()
    }

    func testRotationBeforeRecoveryCommitKeepsTheSelectionAndJournal() throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try fixture.stageIntent()
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        let rotated = AccountSwitchRecoveryFixture.entry("b", token: "new-target-generation")
        let base = fixture.baseService
        let keychain = fixture.keychain
        let reads = OSAllocatedUnfairLock(initialState: 0)
        keychain.beforeRead = { service in
            guard service == base else { return }
            let isFinalCheck = reads.withLock {
                $0 += 1
                return $0 == 2
            }
            if isFinalCheck { keychain.currentUserValues[base] = rotated.credential }
        }
        defer { keychain.beforeRead = nil }

        XCTAssertThrowsError(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store)) {
            XCTAssertEqual($0 as? ClaudeAuthError, .credentialsChanged)
        }

        XCTAssertEqual(keychain.currentUserValues[base], rotated.credential)
        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
    }

    func testNewJournalRejectsDifferentSourceEvenWithIdenticalLogin() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        try fixture.seedLegacyMirrors(fixture.entryA)
        let record = try fixture.stageIntent()
        XCTAssertNotNil(record.sourceID)
        fixture.keychain.currentUserValues.removeValue(forKey: fixture.baseService)
        let writes = fixture.keychain.writeCount

        XCTAssertThrowsError(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store))
        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }

        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertEqual(fixture.keychain.writeCount, writes)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
    }

    func testTargetRecoveryIgnoresUnrelatedCredentialFields() throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        _ = try fixture.stageIntent()
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        var credential = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(fixture.entryB.credential.utf8)) as? [String: Any]
        )
        credential["mcpOAuth"] = ["local": "test-only"]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: credential), as: UTF8.self)
        fixture.keychain.currentUserValues[fixture.baseService] = raw

        XCTAssertTrue(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store))

        XCTAssertEqual(fixture.keychain.currentUserValues[fixture.baseService], raw)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
    }

    func testLegacyJournalAcceptsTheOriginalCompleteState() throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try fixture.stageIntent(legacy: true)
        XCTAssertNil(record.sourceID)
        let raw = try String(contentsOfFile: fixture.journal.path, encoding: .utf8)
        XCTAssertFalse(raw.contains("sourceID"))
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        try fixture.seedLegacyMirrors(fixture.entryB)

        XCTAssertTrue(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store))

        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
    }

    func testExplicitRetryMigratesKnownLegacyPartialWriteAndLeavesMirrorsAlone() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        _ = try fixture.stageIntent(legacy: true)
        fixture.keychain.currentUserValues[fixture.scopedService] = fixture.entryB.credential
        XCTAssertThrowsError(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store))

        try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)

        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        let file = fixture.root.appendingPathComponent(".claude/.credentials.json")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), fixture.entryA.credential)
        XCTAssertNil(try fixture.journal.load())
    }

    func testLegacyRetryRejectsCurrentLoginMissingFromTheVerifiedLegacyRead() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try fixture.stageIntent(legacy: true)
        fixture.keychain.currentUserValues[fixture.scopedService] = fixture.entryB.credential
        let base = fixture.baseService
        let known = fixture.entryA.credential
        let unrelated = AccountSwitchRecoveryFixture.entry("c").credential
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let keychain = fixture.keychain
        keychain.beforeRead = { service in
            guard service == base else { return }
            let read = reads.withLock {
                $0 += 1
                return $0
            }
            if read == 2 || read == 4 { keychain.currentUserValues[base] = unrelated }
            if read == 3 { keychain.currentUserValues[base] = known }
        }
        defer { keychain.beforeRead = nil }
        let writes = keychain.writeCount

        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }

        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertEqual(keychain.writeCount, writes)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
    }

    func testFailedSwitchToThirdAccountCanRetryFromThePreviousMixedState() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let original = try fixture.stageIntent()
        try fixture.switcher.mergeClaudeOAuthAccount(
            fixture.entryB.claudeOAuthAccount,
            at: fixture.root.appendingPathComponent(".claude.json")
        )
        let mixed = try fixture.switcher.readClaudeSwitchState()
        let c = try fixture.store.add(family: "claude", label: "C", identityKey: "acct-c|org-c", id: "profile-c")
        let entryC = AccountSwitchRecoveryFixture.entry("c")
        try fixture.switcher.saveSnapshot(entryC, for: c)
        let base = fixture.baseService
        fixture.keychain.beforeWrite = { service, _ in
            if service == base { throw SwitchRecoveryKeychain.Failure.injected }
        }

        await assertSwitchFails { try await fixture.selectionSwitcher.switchAuthentication(to: c, in: fixture.store) }

        let failed = try XCTUnwrap(fixture.journal.load())
        XCTAssertNotEqual(failed.id, original.id)
        XCTAssertEqual(failed.selectedProfileID, c.id)
        XCTAssertEqual(try fixture.switcher.readClaudeSwitchState(), mixed)
        fixture.keychain.beforeWrite = nil

        try await fixture.selectionSwitcher.switchAuthentication(to: c, in: fixture.store)

        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), entryC)
        XCTAssertEqual(try fixture.freshStore().preferredProfileID(family: "claude"), c.id)
        XCTAssertNil(try fixture.journal.load())
        try fixture.assertSavedAccountsUnchanged()
    }

    func testRetryAfterAccountStagingRecognizesThePreviouslyObservedExternalLogin() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let external = AccountSwitchRecoveryFixture.entry("c")
        try fixture.switcher.applySharedAuthentication(external, family: "claude")
        let base = fixture.baseService
        fixture.keychain.beforeWrite = { service, _ in
            if service == base { throw SwitchRecoveryKeychain.Failure.injected }
        }
        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }
        fixture.keychain.beforeWrite = nil
        let record = try XCTUnwrap(fixture.journal.load())
        try fixture.switcher.mergeClaudeOAuthAccount(
            fixture.entryB.claudeOAuthAccount,
            at: fixture.root.appendingPathComponent(".claude.json")
        )
        let rotated = AccountSwitchRecoveryFixture.entry("c", token: "rotated-c")
        fixture.keychain.currentUserValues[base] = rotated.credential
        fixture.http.identities["rotated-c"] = "acct-c|org-c"

        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }

        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertEqual(fixture.keychain.currentUserValues[base], rotated.credential)
        fixture.keychain.currentUserValues[base] = external.credential

        try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)

        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), fixture.entryB)
        XCTAssertEqual(try fixture.freshStore().preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
        try fixture.assertSavedAccountsUnchanged()
    }

    func testRetryRecognizesExactStagedAccountWhenThePreviousLoginWasSignedOut() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let base = fixture.baseService
        fixture.keychain.currentUserValues.removeValue(forKey: base)
        let stateURL = fixture.root.appendingPathComponent(".claude.json")
        try fixture.switcher.mergeClaudeOAuthAccount(nil, at: stateURL)
        fixture.keychain.beforeWrite = { service, _ in
            if service == base { throw SwitchRecoveryKeychain.Failure.injected }
        }
        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }
        fixture.keychain.beforeWrite = nil
        let record = try XCTUnwrap(fixture.journal.load())
        try fixture.switcher.mergeClaudeOAuthAccount(
            AccountSwitchRecoveryFixture.entry("c").claudeOAuthAccount,
            at: stateURL
        )

        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }
        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertNil(fixture.keychain.currentUserValues[base])
        try fixture.switcher.mergeClaudeOAuthAccount(fixture.entryB.claudeOAuthAccount, at: stateURL)

        try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)

        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), fixture.entryB)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
    }

    func testFailedSwitchRepairsAccountMetadataForTheVerifiedRotatedDeparture() async throws {
        for failRecoveryCommit in [false, true] {
            let fixture = try AccountSwitchRecoveryFixture(test: self, synchronize: { !failRecoveryCommit })
            let rotated = AccountSwitchRecoveryFixture.entry("a", token: "rotated-a")
            let keychain = fixture.keychain
            let base = fixture.baseService
            keychain.beforeWrite = { service, _ in
                guard service == base else { return }
                keychain.currentUserValues[base] = rotated.credential
                throw SwitchRecoveryKeychain.Failure.injected
            }

            await assertSwitchFails {
                try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
            }
            keychain.beforeWrite = nil

            XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), rotated)
            XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
            XCTAssertEqual(try fixture.journal.load() != nil, failRecoveryCommit)

            let reloaded = try fixture.freshStore()
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: reloaded)

            XCTAssertEqual(try fixture.switcher.loadSnapshot(for: fixture.a), rotated)
            XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), fixture.entryB)
            XCTAssertEqual(reloaded.preferredProfileID(family: "claude"), fixture.b.id)
            XCTAssertNil(try fixture.journal.load())
        }
    }

    func testFailedSwitchPreservesUnrelatedTokenAndStagedMetadataWhenOwnershipDiffers() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let unrelated = AccountSwitchRecoveryFixture.entry("c")
        fixture.http.identities["token-c"] = "acct-c|org-c"
        let keychain = fixture.keychain
        let base = fixture.baseService
        keychain.beforeWrite = { service, _ in
            guard service == base else { return }
            keychain.currentUserValues[base] = unrelated.credential
            throw SwitchRecoveryKeychain.Failure.injected
        }

        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }
        keychain.beforeWrite = nil
        let record = try XCTUnwrap(fixture.journal.load())
        let unresolved = try fixture.switcher.readClaudeSwitchState()
        XCTAssertEqual(unresolved.credentials, [unrelated.credential])
        XCTAssertEqual(unresolved.accounts, [fixture.entryB.claudeOAuthAccount])

        await assertSwitchFails {
            try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)
        }

        XCTAssertEqual(try fixture.switcher.readClaudeSwitchState(), unresolved)
        XCTAssertEqual(try fixture.journal.load(), record)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
        try fixture.assertSavedAccountsUnchanged()
    }

    func testVerifiedTargetRotationFinishesSelectionWithoutRewritingAuthentication() async throws {
        for isExplicitRetry in [false, true] {
            let fixture = try AccountSwitchRecoveryFixture(test: self)
            _ = try stageModernIntent(in: fixture)
            try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
            let renewed = AccountSwitchRecoveryFixture.entry("b", token: "renewed-target")
            fixture.http.identities["renewed-target"] = fixture.b.identityKey
            fixture.keychain.currentUserValues[fixture.baseService] = renewed.credential
            let writes = fixture.keychain.writeCount
            let reloaded = try fixture.freshStore()

            if isExplicitRetry {
                try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: reloaded)
            } else {
                let recovered = try await fixture.selectionSwitcher.recoverInterruptedSwitchAfterStartup(
                    in: reloaded,
                    allowInteraction: false
                )
                XCTAssertTrue(recovered)
            }

            XCTAssertEqual(fixture.http.requests.count, 1)
            XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), renewed)
            XCTAssertEqual(fixture.keychain.writeCount, writes)
            XCTAssertEqual(reloaded.preferredProfileID(family: "claude"), fixture.b.id)
            XCTAssertNil(try fixture.journal.load())
            try fixture.assertSavedAccountsUnchanged()
        }
    }

    func testSwitchFinishesWhenTheTargetTokenRotatesBeforeVerification() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let renewed = AccountSwitchRecoveryFixture.entry("b", token: "renewed-target")
        fixture.http.identities["renewed-target"] = fixture.b.identityKey
        let keychain = fixture.keychain
        let base = fixture.baseService
        let target = fixture.entryB.credential
        keychain.beforeRead = { service in
            if service == base, keychain.currentUserValues[base] == target {
                keychain.currentUserValues[base] = renewed.credential
            }
        }
        defer { keychain.beforeRead = nil }

        try await fixture.selectionSwitcher.switchAuthentication(to: fixture.b, in: fixture.store)

        XCTAssertEqual(fixture.http.requests.count, 1)
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), renewed)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
        try fixture.assertSavedAccountsUnchanged()
    }

    func testVerifiedTargetRotationKeepsJournalIfSharedCredentialChangesDuringProof() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try stageModernIntent(in: fixture)
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        let renewed = AccountSwitchRecoveryFixture.entry("b", token: "renewed-target")
        let newer = AccountSwitchRecoveryFixture.entry("b", token: "renewed-again")
        fixture.http.identities["renewed-target"] = fixture.b.identityKey
        fixture.keychain.currentUserValues[fixture.baseService] = renewed.credential
        let keychain = fixture.keychain
        let base = fixture.baseService
        fixture.http.beforeResponse = { keychain.currentUserValues[base] = newer.credential }
        let writes = keychain.writeCount

        do {
            try await fixture.selectionSwitcher.recoverInterruptedSwitchAfterStartup(in: fixture.store)
            XCTFail("Expected generation change to prevent selection")
        } catch {
            XCTAssertEqual(error as? ClaudeAuthError, .credentialsChanged)
        }

        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), newer)
        XCTAssertEqual(keychain.writeCount, writes)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
        XCTAssertEqual(try fixture.journal.load(), record)
        try fixture.assertSavedAccountsUnchanged()
    }

    func testTargetRotationRequiresTheExactSavedAccountMetadata() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try stageModernIntent(in: fixture)
        var changed = AccountSwitchRecoveryFixture.entry("b", token: "renewed-target")
        changed.claudeOAuthAccount = #"{"accountUuid":"acct-b","emailAddress":"other","organizationUuid":"org-b"}"#
        try fixture.switcher.applySharedAuthentication(changed, family: "claude")
        let before = try fixture.switcher.readClaudeSwitchState()
        let writes = fixture.keychain.writeCount

        do {
            try await fixture.selectionSwitcher.recoverInterruptedSwitchAfterStartup(in: fixture.store)
            XCTFail("Expected changed account metadata to prevent selection")
        } catch {
            XCTAssertEqual(error as? AccountCredentialSwitcher.Error, .switchRecoveryRequired)
        }

        XCTAssertTrue(fixture.http.requests.isEmpty)
        XCTAssertEqual(try fixture.switcher.readClaudeSwitchState(), before)
        XCTAssertEqual(fixture.keychain.writeCount, writes)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
        XCTAssertEqual(try fixture.journal.load(), record)
    }

    private func stageModernIntent(in fixture: AccountSwitchRecoveryFixture) throws -> AccountSwitchJournal.Record {
        let original = try fixture.stageIntent()
        var record = original
        let before = try fixture.switcher.readClaudeSwitchState()
        record.retryStateFingerprints = try before.retryStateFingerprints(
            staging: XCTUnwrap(fixture.entryB.claudeOAuthAccount),
            identity: fixture.b.identityKey
        )
        try fixture.journal.save(record, replacing: original)
        return record
    }

    func testRecoveryReadsTheSharedLoginWithTheCLIToolInBothRefreshModes() async throws {
        for isManual in [false, true] {
            let fixture = try AccountSwitchRecoveryFixture(test: self)
            _ = try fixture.stageIntent()
            try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
            let beforeCLIReads = fixture.keychain.cliSharedReadServices.count
            let beforeNativeReads = fixture.keychain.nativeReads.count
            let store = try fixture.freshStore()
            let result = try await ProviderRefreshContext.$isManual.withValue(isManual) {
                try await fixture.importer.reconcileSelectedClaudeSharedAuthenticationAfterStartup(in: store)
            }

            let cliReads = fixture.keychain.cliSharedReadServices.dropFirst(beforeCLIReads)
            let nativeReads = fixture.keychain.nativeReads.dropFirst(beforeNativeReads)
            XCTAssertEqual(result, .updated(profileID: fixture.b.id))
            XCTAssertTrue(cliReads.contains(fixture.baseService))
            XCTAssertFalse(nativeReads.contains { $0.service == fixture.baseService })
            XCTAssertNil(try fixture.journal.load())
        }
    }

    func testRecoveryKeepsSelectionAndJournalWhileTheSharedLoginIsLocked() async throws {
        let fixture = try AccountSwitchRecoveryFixture(test: self)
        let record = try fixture.stageIntent()
        try fixture.switcher.applySharedAuthentication(fixture.entryB, family: "claude")
        do {
            let lock = try ClaudeLegacyShellMigration.acquireSharedLoginLock(home: fixture.root)
            defer { withExtendedLifetime(lock) {} }
            XCTAssertThrowsError(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store)) {
                XCTAssertEqual($0 as? ClaudeShellLoginMigrationError, .busy)
            }
            do {
                try await fixture.selectionSwitcher.recoverInterruptedSwitchAfterStartup(
                    in: fixture.store,
                    allowInteraction: false
                )
                XCTFail("Recovery should wait for the current shared login operation to finish")
            } catch {
                XCTAssertEqual(error as? ClaudeShellLoginMigrationError, .busy)
            }
            XCTAssertEqual(try fixture.journal.load(), record)
            XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)
        }

        XCTAssertTrue(try fixture.selectionSwitcher.recoverInterruptedSwitch(in: fixture.store))
        XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
        XCTAssertNil(try fixture.journal.load())
    }

    func testPeerJournalBlocksSharedWritesAndOwnJournalCanRetryAfterPeerRecovery() async throws {
        for hasOwnJournal in [false, true] {
            let fixture = try AccountSwitchRecoveryFixture(test: self)
            let record = try fixture.stageIntent()
            try fixture.journal.clear(record)
            let production = StorageNamespace.productionBundleIdentifier
            let peerID = AppBundleLocator.current.bundleIdentifier == production ? production + ".dev" : production
            let peerNamespace = StorageNamespace(bundleIdentifier: peerID)
            let support = fixture.root.appendingPathComponent("Library/Application Support")
            let ownJournal = AccountSwitchJournal(
                path: support.appendingPathComponent(
                    "\(StorageNamespace.current.name)/AccountSignIn/claude-switch.json"
                ).path
            )
            let peerJournal = AccountSwitchJournal(
                path: support.appendingPathComponent("\(peerNamespace.name)/AccountSignIn/claude-switch.json").path
            )
            try peerJournal.save(record, replacing: nil)
            if hasOwnJournal {
                try ownJournal.save(record, replacing: nil)
                try fixture.switcher.mergeClaudeOAuthAccount(
                    fixture.entryB.claudeOAuthAccount,
                    at: fixture.root.appendingPathComponent(".claude.json")
                )
            }
            let switcher = AccountSelectionSwitcher(switcher: fixture.switcher, journal: ownJournal)
            let writesBefore = fixture.keychain.writeCount
            let before = try fixture.switcher.readClaudeSwitchState()

            do {
                try await switcher.switchAuthentication(to: fixture.b, in: fixture.store)
                XCTFail("Expected the peer journal to block changing shared authentication")
            } catch {
                XCTAssertEqual(error as? ClaudeShellLoginMigrationError, .pendingSwitch)
            }

            XCTAssertEqual(try peerJournal.load(), record)
            XCTAssertEqual(try ownJournal.load(), hasOwnJournal ? record : nil)
            XCTAssertEqual(fixture.keychain.writeCount, writesBefore)
            XCTAssertEqual(try fixture.switcher.readClaudeSwitchState(), before)
            XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.a.id)

            try peerJournal.clear(record)
            try await switcher.switchAuthentication(to: fixture.b, in: fixture.store)

            XCTAssertEqual(fixture.store.preferredProfileID(family: "claude"), fixture.b.id)
            XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "claude"), fixture.entryB)
            XCTAssertNil(try ownJournal.load())
        }
    }
}
