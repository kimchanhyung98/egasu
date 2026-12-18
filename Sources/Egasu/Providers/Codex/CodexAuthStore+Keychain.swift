import CryptoKit
import Darwin
import Foundation

extension CodexAuthStore {
    /// Codex CLI와 동일하게 정규화한 홈 경로의 SHA-256 앞 16자리로 항목 선택.
    static func keychainAccount(home: String) -> String {
        let path = expandHome(home)
        let resolved = realpath(path, nil)
        defer { free(resolved) }
        let canonical = resolved.map { String(cString: $0) } ?? path
        let bytes = SHA256.hash(data: Data(canonical.utf8)).prefix(8)
        return "cli|" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    var keychainAccount: String {
        Self.keychainAccount(home: codexHome() ?? "~/.codex")
    }

    func loadKeychainAuth() -> CodexAuthState? {
        try? readKeychainAuth()
    }

    func loadKeychainAuth(allowInteraction: Bool) throws -> CodexAuthState? {
        try readKeychainAuth(allowInteraction: allowInteraction)
    }

    func readKeychainAuth(expectedAccount: String? = nil, allowInteraction: Bool? = nil) throws -> CodexAuthState? {
        guard scope == .standard else { return nil }
        let account = keychainAccount
        if let expectedAccount, account != expectedAccount { return nil }
        guard let value = try readKeychainValue(account: account, allowInteraction: allowInteraction),
            let auth = Self.parseAuth(value), Self.hasTokenLikeAuth(auth)
        else { return nil }
        return CodexAuthState(
            auth: auth,
            source: .keychain(account: account),
            sourceText: value,
            usesNativeKeychainRead: allowInteraction != nil
        )
    }

    /// 승인 정책이 지정된 경로는 네이티브 판독 유지, 항목 부재 시 다른 홈으로 대체 금지.
    func readKeychainValue(account: String, allowInteraction: Bool?) throws -> String? {
        if let allowInteraction {
            return try keychain.readGenericPassword(
                service: Self.keychainService,
                account: account,
                allowInteraction: allowInteraction
            )
        }
        return try keychain.readGenericPassword(service: Self.keychainService, account: account)
    }
}
