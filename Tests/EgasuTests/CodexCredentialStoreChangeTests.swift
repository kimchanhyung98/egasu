import XCTest

@testable import Egasu

@MainActor
final class CodexCredentialStoreChangeTests: XCTestCase {
    private typealias Fixture = CodexReSignInRecoveryTests.Fixture

    func testEverySwitchRechecksOnlyTheHomeCredentialStore() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.store.add(family: "codex", label: "B", identityKey: "workspace-b")
        let credentials = fixture.credential("token-b", account: "workspace-b")
        try fixture.switcher.saveSnapshot(credentials, for: target)
        try fixture.switcher.applySharedAuthentication(fixture.previous, family: "codex")
        let selection = AccountSelectionSwitcher(switcher: fixture.switcher)
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        let prefix = """
            # cli_auth_credentials_store = "keyring"
            instructions = '''
            cli_auth_credentials_store = "auto"
            '''
            mcp_oauth_credentials_store = "auto"

            """
        let suffix = "\r\n[profiles.example]\r\ncli_auth_credentials_store = 'keyring'"
        let first = prefix + "cli_auth_credentials_store = \"auto\" # keep" + suffix
        try Data(first.utf8).write(to: config)

        try await selection.switchAuthentication(to: target, in: fixture.store)

        let expected = prefix + "cli_auth_credentials_store = \"file\" # keep" + suffix
        XCTAssertEqual(try Data(contentsOf: config), Data(expected.utf8))
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "codex"), credentials)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "codex"), target.id)

        let second = "\t'cli_auth_credentials_store'\t= 'keyring'" + suffix
        try Data(second.utf8).write(to: config, options: .atomic)
        try await selection.switchAuthentication(to: fixture.profile, in: fixture.store)

        XCTAssertEqual(try Data(contentsOf: config), Data(("\t'cli_auth_credentials_store'\t= 'file'" + suffix).utf8))
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "codex"), fixture.previous)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "codex"), fixture.profile.id)
    }

    func testEscapedStoreKeyAndFoldedValueAreMatchedByTheirParsedValue() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let home = fixture.switcher.sharedHomePath(family: "codex")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        let key = #""cli_auth_credentials_stor\u0065""#
        let prefix = "other = \"auto\"\ninstructions = '''\n\(key) = \"auto\"\n'''\n"
        let suffix = " # keep\n[other_table]\ncli_auth_credentials_store = 'auto'\n"
        for (input, expected) in [
            ("\(key) = \"auto\"", "\(key) = \"file\""),
            ("cli_auth_credentials_store = \"\"\"key\\\n  ring\"\"\"", "cli_auth_credentials_store = \"\"\"file\"\"\""),
        ] {
            let original = Data((prefix + input + suffix).utf8)
            try original.write(to: config)
            let change = try XCTUnwrap(CodexCredentialStoreChange.apply(in: home))
            XCTAssertEqual(try Data(contentsOf: config), Data((prefix + expected + suffix).utf8))
            change.rollback()
            XCTAssertEqual(try Data(contentsOf: config), original)
        }
    }

    func testFileAndDefaultStoresNeedNoWrite() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let home = fixture.switcher.sharedHomePath(family: "codex")
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        XCTAssertNil(try CodexCredentialStoreChange.apply(in: home))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        for text in ["cli_auth_credentials_store = 'file'", "[example]\ncli_auth_credentials_store = 'auto'"] {
            try Data(text.utf8).write(to: config)
            XCTAssertNil(try CodexCredentialStoreChange.apply(in: home))
            XCTAssertEqual(try Data(contentsOf: config), Data(text.utf8))
        }
    }

    func testInvalidOrEphemeralConfigurationStopsBeforeReplacingLogin() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let target = try fixture.store.add(family: "codex", label: "B", identityKey: "workspace-b")
        try fixture.switcher.saveSnapshot(fixture.credential("token-b", account: "workspace-b"), for: target)
        try fixture.switcher.applySharedAuthentication(fixture.previous, family: "codex")
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        let selection = AccountSelectionSwitcher(switcher: fixture.switcher)
        for value in [
            "'ephemeral'", "'unexpected'", "true", "'auto'\n[invalid", "'file'\n[invalid",
            "'auto'\ncli_auth_credentials_store = 'file'",
        ] {
            let data = Data("cli_auth_credentials_store = \(value)".utf8)
            try data.write(to: config)
            do {
                try await selection.switchAuthentication(to: target, in: fixture.store)
                XCTFail("The invalid configuration must prevent switching")
            } catch is CodexCredentialStoreChange.ConfigurationError {}
            XCTAssertEqual(try Data(contentsOf: config), data)
            XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "codex"), fixture.previous)
            XCTAssertEqual(fixture.store.preferredProfileID(family: "codex"), fixture.profile.id)
        }
    }

    func testFailedSnapshotSaveRestoresThePreviousLoginAndStore() async throws {
        let keychain = ReplacementWriteKeychain()
        let fixture = try Fixture(keychain: keychain)
        defer { fixture.cleanUp() }
        let target = try fixture.store.add(family: "codex", label: "B", identityKey: "workspace-b")
        var credentials = fixture.credential("token-b", account: "workspace-b")
        credentials.codexStaleSharedCredentialFingerprints = [CodexAuthStore.credentialFingerprint("older")]
        try fixture.switcher.saveSnapshot(credentials, for: target)
        try fixture.switcher.applySharedAuthentication(fixture.previous, family: "codex")
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        let original = Data("cli_auth_credentials_store = 'keyring'".utf8)
        try original.write(to: config)
        // 출발 계정 보존 후 전환 대상의 동기화 상태를 저장하는 시점에 실패.
        keychain.onNextWrite = {
            keychain.onNextWrite = {
                XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "cli_auth_credentials_store = 'file'")
                throw KeychainError.writeFailed("Fixture write failure")
            }
        }
        do {
            try await AccountSelectionSwitcher(switcher: fixture.switcher)
                .switchAuthentication(to: target, in: fixture.store)
            XCTFail("The target snapshot could not be saved")
        } catch is KeychainError {}
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "codex"), fixture.previous)
        XCTAssertEqual(fixture.store.preferredProfileID(family: "codex"), fixture.profile.id)
    }

    func testFailedSwitchKeepsFileStorageForANewerLoginWithoutAPreviousLogin() async throws {
        let keychain = ReplacementWriteKeychain()
        let fixture = try Fixture(keychain: keychain)
        defer { fixture.cleanUp() }
        let target = try fixture.store.add(family: "codex", label: "B", identityKey: "workspace-b")
        var credentials = fixture.credential("token-b", account: "workspace-b")
        credentials.codexStaleSharedCredentialFingerprints = [CodexAuthStore.credentialFingerprint("older")]
        try fixture.switcher.saveSnapshot(credentials, for: target)
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        try FileManager.default.createDirectory(
            at: config.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("cli_auth_credentials_store = 'keyring'".utf8).write(to: config)
        let later = fixture.credential("token-c", account: "workspace-c")
        let auth = fixture.root.appendingPathComponent(".codex/auth.json")
        keychain.onNextWrite = {
            try later.credential.write(to: auth, atomically: true, encoding: .utf8)
            throw KeychainError.writeFailed("Fixture write failure")
        }
        do {
            try await AccountSelectionSwitcher(switcher: fixture.switcher)
                .switchAuthentication(to: target, in: fixture.store)
            XCTFail("The target snapshot could not be saved")
        } catch is KeychainError {}
        XCTAssertEqual(try fixture.switcher.readSharedAuthentication(family: "codex"), later)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "cli_auth_credentials_store = 'file'")
    }

    func testVerifiedReplacementSurvivesCleanupFailure() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let displaced = fixture.root.appendingPathComponent("config.toml.egasu-recovery")
        let target = fixture.root.appendingPathComponent("config.toml")
        let original = Data("cli_auth_credentials_store = 'auto'".utf8)
        let updated = Data("cli_auth_credentials_store = 'file'".utf8)
        try original.write(to: displaced)
        try updated.write(to: target)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: displaced.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: displaced.path) }

        var cleanupFailure: Error?
        let verified = try LocalTextFileAccessor.verifyExchangedFile(
            at: displaced,
            target: target,
            expected: original,
            updated: updated,
            onCleanupFailure: { cleanupFailure = $0 }
        )

        XCTAssertTrue(verified)
        XCTAssertNotNil(cleanupFailure)
        XCTAssertEqual(try Data(contentsOf: target), updated)
        XCTAssertEqual(try Data(contentsOf: displaced), original)
    }

    func testRollbackPreservesSubsequentEditsAndTheHomeSymlink() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let home = fixture.switcher.sharedHomePath(family: "codex")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let config = fixture.root.appendingPathComponent(".codex/config.toml")
        let target = fixture.root.appendingPathComponent("linked.toml")
        try Data("cli_auth_credentials_store = 'auto'".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        let change = try XCTUnwrap(CodexCredentialStoreChange.apply(in: home))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "cli_auth_credentials_store = 'file'")
        let edit = Data("cli_auth_credentials_store = 'file'\nmodel = 'other'".utf8)
        try edit.write(to: target)
        change.rollback()
        XCTAssertEqual(try Data(contentsOf: config), edit)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: config.path), target.path)
    }
}
