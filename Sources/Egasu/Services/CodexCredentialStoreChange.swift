import Foundation
import TOMLDecoder

/// 계정 전환 때 공유 홈의 CLI 인증 저장소만 변경하고, 실패 시 이번에 쓴 설정만 복원.
struct CodexCredentialStoreChange {
    struct ConfigurationError: LocalizedError, UserPresentableError, CategorizedError {
        var errorCategory: ErrorCategory { .storage }
        var errorDescription: String? { presentationMessage.key }
        var presentationMessage: LocalizedMessage {
            .init(
                "Check the TOML syntax and file permissions for ~/.codex/config.toml. Set cli_auth_credentials_store to \"file\" before switching accounts."
            )
        }
    }

    private let path: URL
    private let target: URL
    private let original: Data
    private let updated: Data

    static func apply(in home: String) throws -> Self? {
        let path = URL(fileURLWithPath: home).appendingPathComponent("config.toml")
        let target = path.resolvingSymlinksInPath()
        do {
            guard let data = try LocalTextFileAccessor().readDataIfPresent(target.path),
                let updated = try fileConfiguration(data)
            else { return nil }
            let change = Self(path: path, target: target, original: data, updated: updated)
            try change.replace(data, with: updated)
            return change
        } catch {
            // TOML 파싱 오류에 포함될 수 있는 사용자 설정 원문은 노출하지 않음.
            throw ConfigurationError()
        }
    }

    private static func fileConfiguration(_ data: Data) throws -> Data? {
        let key = "cli_auth_credentials_store"
        let table = try TOMLTable(source: data)
        guard table.contains(key: key) else { return nil }
        let store = try table.string(forKey: key)
        if store == "file" { return nil }
        guard store == "auto" || store == "keyring" else { throw ConfigurationError() }

        // 디코딩된 키와 값으로 후보를 확인하고, 문자열이나 하위 테이블 안의 예시는 루트 값 재검증으로 제외.
        let text = String(decoding: data, as: UTF8.self)
        let assignment = /(?m)^[ \t]*(?:'?cli_auth_credentials_store'?|"[^"\r\n]+")[ \t]*=[ \t]*("""|'''|"|')/
        for match in text.matches(of: assignment) {
            let start = match.range.upperBound
            guard let end = text[start...].firstRange(of: match.1),
                let parsed = try? TOMLTable(source: String(text[match.range.lowerBound..<end.upperBound])),
                (try? parsed.string(forKey: key)) == store
            else { continue }
            var candidate = text
            candidate.replaceSubrange(start..<end.lowerBound, with: "file")
            if try TOMLTable(source: candidate).string(forKey: key) == "file" {
                return Data(candidate.utf8)
            }
        }
        throw ConfigurationError()
    }

    private func replace(_ expected: Data, with replacement: Data) throws {
        let files = LocalTextFileAccessor()
        let temporary = target.deletingLastPathComponent().appendingPathComponent(
            "config.toml.\(UUID().uuidString).egasu-recovery"
        )
        guard path.resolvingSymlinksInPath() == target,
            try LocalTextFileAccessor.readRegularFile(target) == expected
        else { throw ConfigurationError() }
        try files.writeText(temporary.path, String(decoding: replacement, as: UTF8.self))
        var exchanged = false
        defer { if !exchanged { try? files.remove(temporary.path) } }
        let permissions = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
        }
        try LocalTextFileAccessor.exchangeFiles(temporary, with: target)
        exchanged = true
        guard
            try LocalTextFileAccessor.verifyExchangedFile(
                at: temporary,
                target: target,
                expected: expected,
                updated: replacement,
                onCleanupFailure: { error in
                    AppDiagnostics.failure(
                        .accountSwitch,
                        error: error,
                        providerID: "codex",
                        localContext: "remove displaced Codex configuration"
                    )
                }
            )
        else { throw ConfigurationError() }
    }

    func rollback() {
        do {
            try replace(updated, with: original)
        } catch {
            AppDiagnostics.failure(
                .accountRollback,
                error: error,
                providerID: "codex",
                localContext: "restore Codex credential store"
            )
        }
    }
}
