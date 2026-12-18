import XCTest

@testable import Egasu

final class CodexHomeKeychainTests: XCTestCase {
    private let credential = #"{"tokens":{"access_token":"original","account_id":"acct"}}"#

    func testCLIAccountUsesFirstEightHashBytesOfResolvedHome() throws {
        XCTAssertEqual(CodexAuthStore.keychainAccount(home: "/Users/fixture/.codex"), "cli|e425276ea4797f46")
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let alias = root.appendingPathComponent("alias")
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(at: alias, withDestinationURL: home)
        XCTAssertEqual(
            CodexAuthStore.keychainAccount(home: home.path),
            CodexAuthStore.keychainAccount(home: alias.path)
        )
    }

    func testNoOtherHomeFallbackForEitherReadPath() throws {
        let keychain = HomeKeychain()
        let first = store("/fixture/first", keychain)
        let second = store("/fixture/second", keychain)
        keychain.items[second.keychainAccount] = credential
        XCTAssertNil(first.loadKeychainAuth())
        XCTAssertNil(try first.loadKeychainAuth(allowInteraction: false))
        XCTAssertNotNil(try second.loadKeychainAuth(allowInteraction: true))
        XCTAssertEqual(keychain.interactions, [false, true])
        XCTAssertTrue(keychain.writes.isEmpty)
    }

    @MainActor
    func testLaunchProbesSelectedHomeAndImportOnlyReadsDefaultHome() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let keychain = HomeKeychain()
        let other = CodexAuthStore.keychainAccount(home: "/fixture/other")
        keychain.items[other] = credential
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment(["CODEX_HOME": "/fixture/selected"]),
            files: FakeFiles(),
            keychain: keychain,
            homeDirectory: { home }
        )
        XCTAssertEqual(observer.observeCodex(), .absent)
        XCTAssertEqual(keychain.probes, [CodexAuthStore.keychainAccount(home: "/fixture/selected")])
        XCTAssertTrue(keychain.reads.isEmpty)

        let importer = AccountCredentialImporter(
            keychain: keychain,
            environment: FakeEnvironment(["CODEX_HOME": "/fixture/other"]),
            homeDirectory: home
        )
        let sharedHome = home.resolvingSymlinksInPath().appendingPathComponent(".codex")
        let account = CodexAuthStore.keychainAccount(home: sharedHome.path)
        XCTAssertNil(try importer.readDefaultCredential(family: "codex"))
        keychain.items[account] = credential
        XCTAssertEqual(try importer.readDefaultCredential(family: "codex")?.identityKey, "acct")
        XCTAssertEqual(keychain.reads, [account, account])
    }

    func testRotationAndClaimBindingAreConfinedToTheOriginalHome() throws {
        let keychain = HomeKeychain()
        let first = store("/fixture/first", keychain)
        let second = store("/fixture/second", keychain)
        keychain.items = [first.keychainAccount: credential, second.keychainAccount: credential]
        var auth = try XCTUnwrap(first.loadKeychainAuth(allowInteraction: false))
        let other = try XCTUnwrap(second.loadKeychainAuth())
        let originalBinding = try XCTUnwrap(CodexResetClaimBinding(authState: auth))
        XCTAssertNotEqual(originalBinding, try XCTUnwrap(CodexResetClaimBinding(authState: other)))

        auth.auth.tokens?.accessToken = "rotated"
        XCTAssertThrowsError(try second.save(auth))
        XCTAssertTrue(keychain.writes.isEmpty)
        try first.save(auth)
        XCTAssertEqual(keychain.writes, [first.keychainAccount])
        XCTAssertEqual(first.loadKeychainAuth()?.auth.tokens?.accessToken, "rotated")
        XCTAssertEqual(keychain.items[second.keychainAccount], credential)
    }

    private func store(_ home: String, _ keychain: HomeKeychain) -> CodexAuthStore {
        CodexAuthStore(environment: FakeEnvironment(["CODEX_HOME": home]), files: FakeFiles(), keychain: keychain)
    }
}

private final class HomeKeychain: KeychainAccessing, @unchecked Sendable {
    var items: [String: String] = [:]
    var interactions: [Bool] = []
    var writes: [String] = []
    var reads: [String] = []
    var probes: [String] = []

    func genericPasswordExists(service: String, account: String?) -> Bool? {
        XCTAssertEqual(service, CodexAuthStore.keychainService)
        guard let account else {
            XCTFail("Missing Keychain account")
            return nil
        }
        probes.append(account)
        return items[account] != nil
    }

    func readGenericPassword(service: String, account: String) throws -> String? {
        XCTAssertEqual(service, CodexAuthStore.keychainService)
        reads.append(account)
        return items[account]
    }

    func readGenericPassword(service: String, account: String, allowInteraction: Bool) throws -> String? {
        interactions.append(allowInteraction)
        return try readGenericPassword(service: service, account: account)
    }

    func writeGenericPassword(service: String, account: String, value: String) throws {
        XCTAssertEqual(service, CodexAuthStore.keychainService)
        writes.append(account)
        items[account] = value
    }

    func readGenericPassword(service: String) throws -> String? {
        XCTFail("Missing Keychain account")
        return nil
    }

    func writeGenericPassword(service: String, value: String) throws { XCTFail("Missing Keychain account") }
    func deleteGenericPassword(service: String) throws { XCTFail("Unexpected delete") }
}
