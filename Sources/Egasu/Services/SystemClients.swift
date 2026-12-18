import Darwin
import Foundation
import SQLite3
import Security

protocol EnvironmentReading: Sendable {
    func value(for name: String) -> String?
}

struct ProcessEnvironmentReader: EnvironmentReading {
    var processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    var shellEnvironment: LoginShellEnvironment = .shared
    var launchSnapshot: @Sendable () -> ShellEnvironmentSnapshot? = { ShellEnvironmentSnapshotStore.launchSnapshot }

    private static let identityKeys = Set(ShellEnvironmentSnapshot.capturedKeys)

    func value(for name: String) -> String? {
        // process 환경 우선(launchd·`launchctl setenv`·터미널 launch), 다음 login-shell 캡처 — Finder/Dock launch에서도 shell profile export 해석.
        if let value = processEnvironment[name]?.nilIfEmpty {
            return value
        }
        // identity 관련 키는 persisted shell-environment snapshot에 세션 내내 고정 — 모든 reader가 같은 home override를 해석해 shared snapshot cache 오염 방지.
        // 변경된 export는 다음 launch부터 적용; 그 외 키는 live 캡처 사용.
        if Self.identityKeys.contains(name),
            let snapshot = launchSnapshot(),
            snapshot.pinnedKeys.contains(name)
        {
            return snapshot.values[name]?.nilIfEmpty
        }
        return shellEnvironment.value(for: name)
    }
}

protocol TextFileAccessing: Sendable {
    func exists(_ path: String) -> Bool
    func readDataIfPresent(_ path: String) throws -> Data?
    /// UTF-8 파일 존재 시 read — `nil`은 경로 부재만 의미.
    /// 권한·인코딩 실패는 throw — 저장소 고장을 로그아웃으로 오인 금지.
    func readTextIfPresent(_ path: String) throws -> String?
    func readText(_ path: String) throws -> String
    func writeText(_ path: String, _ text: String) throws
    /// `path` 파일 삭제 — 부재는 에러 아님(이미 목적 달성 상태).
    func remove(_ path: String) throws
}

extension TextFileAccessing {
    func readDataIfPresent(_ path: String) throws -> Data? {
        try readTextIfPresent(path).map { Data($0.utf8) }
    }

    /// 테스트 double용 호환 경로 — production accessor는 read 에러를 직접 분류해 exists-then-read race 없음.
    func readTextIfPresent(_ path: String) throws -> String? {
        guard exists(path) else { return nil }
        return try readText(path)
    }
}

struct LocalTextFileAccessor: TextFileAccessing {
    /// credential·token 파일의 타 로컬 계정 읽기 금지 계약.
    /// 목적지 디렉터리의 private 임시 파일에 쓰고 flush 후 rename — 교체는 원자적, 노출 시점부터 mode 0600 보장.
    private static let privateFileMode = mode_t(S_IRUSR | S_IWUSR)

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: expandHome(path))
    }

    func readDataIfPresent(_ path: String) throws -> Data? {
        // 대상이 없는 심볼릭 링크는 경로 부재이며 순환 링크는 읽기 오류.
        guard let resolved = realpath(expandHome(path), nil) else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        do {
            return try Self.readRegularFile(URL(fileURLWithPath: String(cString: resolved)))
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    static func readRegularFile(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        return try handle.readToEnd() ?? Data()
    }

    static func exchangeFiles(_ first: URL, with second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// 실제 교체된 파일을 검사. 다른 편집을 발견하면 복원하고, 추가 경합 시 그 파일도 보존.
    static func verifyExchangedFile(
        at displaced: URL,
        target: URL,
        expected: Data,
        updated: Data,
        onCleanupFailure: ((Error) -> Void)? = nil
    ) throws -> Bool {
        guard (try? readRegularFile(displaced)) == expected else {
            if (try? readRegularFile(target)) == updated {
                try exchangeFiles(displaced, with: target)
                if (try? readRegularFile(displaced)) == updated {
                    try FileManager.default.removeItem(at: displaced)
                }
            }
            return false
        }
        do {
            try FileManager.default.removeItem(at: displaced)
        } catch {
            guard let onCleanupFailure else { throw error }
            onCleanupFailure(error)
        }
        return true
    }

    func readText(_ path: String) throws -> String {
        try String(contentsOfFile: expandHome(path), encoding: .utf8)
    }

    func readTextIfPresent(_ path: String) throws -> String? {
        do {
            return try readText(path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func writeText(_ path: String, _ text: String) throws {
        let expanded = expandHome(path)
        let parent = URL(fileURLWithPath: expanded).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let destination = URL(fileURLWithPath: expanded)
        let temporary = parent.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = temporary.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, Self.privateFileMode)
        }
        guard descriptor >= 0 else { throw Self.currentPOSIXError() }

        var descriptorIsOpen = true
        var temporaryExists = true
        defer {
            if descriptorIsOpen { _ = Darwin.close(descriptor) }
            if temporaryExists {
                temporary.path.withCString { _ = Darwin.unlink($0) }
            }
        }

        // umask는 생성 시 권한 제거만 가능 — 공개 전 inode에 정확한 private mode 재설정.
        guard Darwin.fchmod(descriptor, Self.privateFileMode) == 0 else {
            throw Self.currentPOSIXError()
        }
        try Self.writeAll(Data(text.utf8), to: descriptor)
        guard Darwin.fsync(descriptor) == 0 else { throw Self.currentPOSIXError() }
        let closeResult = Darwin.close(descriptor)
        descriptorIsOpen = false
        guard closeResult == 0 else { throw Self.currentPOSIXError() }

        let renameResult = temporary.path.withCString { source in
            expanded.withCString { destination in
                Darwin.rename(source, destination)
            }
        }
        guard renameResult == 0 else { throw Self.currentPOSIXError() }
        temporaryExists = false
    }

    func remove(_ path: String) throws {
        // 경로 부재만 삭제 성공으로 처리. 심볼릭 링크는 링크만 지우고 디렉터리는 보존.
        try expandHome(path).withCString { path in
            if Darwin.unlink(path) != 0, errno != ENOENT { throw Self.currentPOSIXError() }
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let result = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw currentPOSIXError()
                }
                guard result > 0 else { throw POSIXError(.EIO) }
                offset += result
            }
        }
    }

    private static func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

protocol SQLiteAccessing: Sendable {
    func queryValue(path: String, sql: String) throws -> String?
    func execute(path: String, sql: String) throws
    /// 값은 SQL 텍스트가 아닌 바인딩으로 전달 — secret의 child process argv 유입 차단.
    func execute(path: String, sql: String, bindings: [String]) throws
    /// 조건부 쓰기의 변경 행 수 반환 — DB 부재는 0, NULL 바인딩 지원.
    func executeChanges(path: String, sql: String, bindings: [String?]) throws -> Int
}

extension SQLiteAccessing {
    func execute(path: String, sql: String, bindings: [String]) throws {
        guard bindings.isEmpty else { throw SQLiteError.boundParametersUnsupported }
        try execute(path: path, sql: sql)
    }

    func executeChanges(path: String, sql: String, bindings: [String?]) throws -> Int {
        throw SQLiteError.boundParametersUnsupported
    }
}

struct SQLiteCLIAccessor: SQLiteAccessing {
    var processRunner: ProcessRunning

    init(processRunner: ProcessRunning = SystemProcessRunner()) {
        self.processRunner = processRunner
    }

    func queryValue(path: String, sql: String) throws -> String? {
        // sqlite3 일반 open은 부재 DB를 생성 가능 — credential probe는 read-only여야 하므로 부재 시 프로세스 실행 전 nil 반환.
        guard try databaseExists(path) else { return nil }
        let result = try run(path: path, sql: sql, readOnly: true)
        guard result.succeeded else {
            throw SQLiteError.queryFailed(result.stderr)
        }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func execute(path: String, sql: String) throws {
        let result = try run(path: path, sql: sql)
        guard result.succeeded else {
            throw SQLiteError.queryFailed(result.stderr)
        }
    }

    func execute(path: String, sql: String, bindings: [String]) throws {
        guard !bindings.isEmpty else { return try execute(path: path, sql: sql) }
        _ = try executePrepared(
            path: path,
            sql: sql,
            bindings: bindings.map { Optional($0) },
            returnsZeroForMissingDatabase: false
        )
    }

    func executeChanges(path: String, sql: String, bindings: [String?]) throws -> Int {
        try executePrepared(path: path, sql: sql, bindings: bindings, returnsZeroForMissingDatabase: true)
    }

    private func executePrepared(
        path: String,
        sql: String,
        bindings: [String?],
        returnsZeroForMissingDatabase: Bool
    ) throws -> Int {
        var handle: OpaquePointer?
        let expanded = expandHome(path)
        // Credential DB 갱신 전용 — 부재 시 schema 없는 빈 DB 생성 금지.
        let openResult = sqlite3_open_v2(expanded, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let handle else {
            let message =
                handle.map { lastErrorMessage($0) }
                ?? String(cString: sqlite3_errstr(openResult))
            sqlite3_close_v2(handle)
            if returnsZeroForMissingDatabase, try databaseExists(path) == false { return 0 }
            throw SQLiteError.queryFailed(message)
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, 1000)

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw SQLiteError.queryFailed(lastErrorMessage(handle))
        }
        defer { sqlite3_finalize(statement) }
        let expectedBindingCount = Int(sqlite3_bind_parameter_count(statement))
        guard expectedBindingCount == bindings.count else {
            throw SQLiteError.queryFailed(
                "SQLite statement expected \(expectedBindingCount) bindings but received \(bindings.count)."
            )
        }
        for (index, binding) in bindings.enumerated() {
            let result: Int32
            if let binding {
                result = sqlite3_bind_text(statement, Int32(index + 1), binding, -1, Self.transientDestructor)
            } else {
                result = sqlite3_bind_null(statement, Int32(index + 1))
            }
            guard result == SQLITE_OK else {
                throw SQLiteError.queryFailed(lastErrorMessage(handle))
            }
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW { step = sqlite3_step(statement) }
        guard step == SQLITE_DONE else {
            throw SQLiteError.queryFailed(lastErrorMessage(handle))
        }
        return Int(sqlite3_changes(handle))
    }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func lastErrorMessage(_ handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }

    private func run(path: String, sql: String, readOnly: Bool = false) throws -> ProcessResult {
        var arguments = ["-batch", "-noheader"]
        if readOnly { arguments.append("-readonly") }
        arguments += [
            "-cmd", ".timeout 1000",
            expandHome(path),
            sql,
        ]
        return try processRunner.run(
            executable: "/usr/bin/sqlite3",
            arguments: arguments,
            environment: [:],
            timeout: 5
        )
    }

    private func databaseExists(_ path: String) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: expandHome(path))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }
}

enum SQLiteError: Error, LocalizedError, Equatable {
    case queryFailed(String)
    case boundParametersUnsupported

    var errorDescription: String? {
        switch self {
        case .queryFailed(let message):
            return message.isEmpty ? "SQLite query failed." : message
        case .boundParametersUnsupported:
            return "This SQLite accessor cannot run statements with bound parameters."
        }
    }
}

protocol KeychainAccessing: Sendable {
    func readAppOwnedPassword(service: String, forCurrentUser: Bool, allowInteraction: Bool) throws -> String?
    func readGenericPassword(service: String) throws -> String?
    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String?
    func genericPasswordExists(service: String) -> Bool?
    func writeGenericPassword(service: String, value: String) throws
    func deleteGenericPassword(service: String) throws
    func deleteGenericPasswordForCurrentUser(service: String) throws
    func readGenericPasswordForCurrentUser(service: String) throws -> String?
    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String?
    func writeGenericPasswordForCurrentUser(service: String, value: String) throws
    /// Claude Code 공유 항목의 CLI 접근 승인을 유지하는 저장.
    func writeCLISharedPassword(service: String, value: String, forCurrentUser: Bool) throws
    /// Claude Code 공유 항목 읽기 — 작성 도구인 `security`로 조회해 앱 승인·partition 상태에 비의존.
    func readCLISharedPassword(service: String, forCurrentUser: Bool) throws -> String?
    /// 명시적 account(`-a`) 스코프의 generic password read — 타 앱이 특정 account 이름으로 저장한 item용.
    func readGenericPassword(service: String, account: String) throws -> String?
    func readGenericPassword(service: String, account: String, allowInteraction: Bool) throws -> String?
    func writeGenericPassword(service: String, account: String, value: String) throws
    func genericPasswordExists(service: String, account: String?) -> Bool?
    /// secret을 읽지 않고 generic password item의 마지막 수정 시각 조회.
    func genericPasswordModificationDate(service: String) throws -> Date?
    func genericPasswordModificationDateForCurrentUser(service: String) throws -> Date?
}

extension KeychainAccessing {
    func writeCLISharedPassword(service: String, value: String, forCurrentUser: Bool) throws {
        if forCurrentUser {
            try writeGenericPasswordForCurrentUser(service: service, value: value)
        } else {
            try writeGenericPassword(service: service, value: value)
        }
    }

    func readCLISharedPassword(service: String, forCurrentUser: Bool) throws -> String? {
        try forCurrentUser
            ? readGenericPasswordForCurrentUser(service: service)
            : readGenericPassword(service: service)
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        try readGenericPassword(service: service)
    }

    func deleteGenericPasswordForCurrentUser(service: String) throws {
        try deleteGenericPassword(service: service)
    }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        try readAppOwnedPassword(service: service, forCurrentUser: true, allowInteraction: allowInteraction)
    }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        try writeGenericPassword(service: service, value: value)
    }

    func genericPasswordModificationDate(service: String) throws -> Date? { nil }

    func genericPasswordModificationDateForCurrentUser(service: String) throws -> Date? {
        try genericPasswordModificationDate(service: service)
    }

    /// secret 읽기 없이 `service` item 존재 여부 probe — `nil`은 probe 자체 실패(잠긴 Keychain·거부), 안전한 해석은 caller별 판단.
    /// 기본 구현(mock용)은 read fallback; `SecurityKeychainAccessor`는 in-process attributes-only probe로 override.
    func genericPasswordExists(service: String) -> Bool? {
        do {
            return try readGenericPassword(service: service) != nil
        } catch {
            return nil
        }
    }
}

struct SecurityKeychainAccessor: KeychainAccessing {
    let processRunner: ProcessRunning
    let appPasswordReader: any GenericPasswordReading
    let passwordWriter: any GenericPasswordWriting
    let sharedPasswordWriter: any GenericPasswordWriting

    init(
        processRunner: ProcessRunning = SystemProcessRunner(),
        passwordWriter: any GenericPasswordWriting = SecurityFrameworkGenericPasswordWriter(),
        sharedPasswordWriter: (any GenericPasswordWriting)? = nil,
        appPasswordReader: any GenericPasswordReading = SecurityFrameworkGenericPasswordReader()
    ) {
        self.processRunner = processRunner
        self.appPasswordReader = appPasswordReader
        self.passwordWriter = passwordWriter
        self.sharedPasswordWriter =
            sharedPasswordWriter ?? SecurityToolGenericPasswordWriter(processRunner: processRunner)
    }

    // exit 44(errSecItemNotFound)만 정당한 "credential 없음" — 그 외 non-zero exit는 실제 실패(잠김·거부·prompt 취소), "not signed in"으로 은폐 금지.
    private static let itemNotFoundExitCode: Int32 = 44

    func readAppOwnedPassword(service: String, forCurrentUser: Bool, allowInteraction: Bool) throws -> String? {
        try appPasswordReader.read(
            service: service,
            account: forCurrentUser ? currentUserAccount() : nil,
            allowInteraction: allowInteraction
        )
    }

    func readGenericPassword(service: String) throws -> String? {
        try readPassword(["find-generic-password", "-s", service, "-w"])
    }

    func readGenericPassword(service: String, allowInteraction: Bool) throws -> String? {
        try appPasswordReader.read(service: service, account: nil, allowInteraction: allowInteraction)
    }

    /// launch 경로용 attributes-only 존재 probe — in-process Security framework 쿼리, secret 미요청·UI 금지로 unlock prompt·launch 지연 불가.
    /// probe 실패(잠김·거부)는 `nil`("unknown")로만 보고 — 확정 답 금지.
    func genericPasswordExists(service: String) -> Bool? {
        genericPasswordExists(service: service, account: nil)
    }

    func genericPasswordExists(service: String, account: String?) -> Bool? {
        guard NativeKeychainAccess.tryAcquire() else {
            AppLog.debug(.keychain, "keychain existence probe skipped: another operation is in progress")
            return nil
        }
        defer { NativeKeychainAccess.release() }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: return nil
        }
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        try readPassword(["find-generic-password", "-a", currentUserAccount(), "-s", service, "-w"])
    }

    func readGenericPasswordForCurrentUser(service: String, allowInteraction: Bool) throws -> String? {
        try appPasswordReader.read(service: service, account: currentUserAccount(), allowInteraction: allowInteraction)
    }

    func readGenericPassword(service: String, account: String, allowInteraction: Bool) throws -> String? {
        try appPasswordReader.read(service: service, account: account, allowInteraction: allowInteraction)
    }

    func writeGenericPassword(service: String, account: String, value: String) throws {
        try writePassword(service: service, account: account, value: value)
    }

    func readGenericPassword(service: String, account: String) throws -> String? {
        try readPassword(["find-generic-password", "-a", account, "-s", service, "-w"])
    }

    func readCLISharedPassword(service: String, forCurrentUser: Bool) throws -> String? {
        let accountArguments = forCurrentUser ? ["-a", currentUserAccount()] : []
        return try readPassword(
            ["find-generic-password"] + accountArguments + ["-s", service, "-w"],
            isSharedCredential: true
        )
    }

    func genericPasswordModificationDate(service: String) throws -> Date? {
        try modificationDate(service: service, account: nil)
    }

    func genericPasswordModificationDateForCurrentUser(service: String) throws -> Date? {
        try modificationDate(service: service, account: currentUserAccount())
    }

    private func modificationDate(service: String, account: String?) throws -> Date? {
        try NativeKeychainAccess.acquire()
        defer { NativeKeychainAccess.release() }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? [String: Any])?[kSecAttrModificationDate as String] as? Date
        case errSecItemNotFound:
            return nil
        default:
            AppLog.warn(.keychain, "keychain modification-date read failed (status \(status))")
            throw KeychainError.readFailed("Keychain metadata read failed (status \(status)).")
        }
    }

    private func readPassword(
        _ arguments: [String],
        isSharedCredential: Bool = false
    ) throws -> String? {
        let result = try processRunner.run(
            executable: "/usr/bin/security",
            arguments: arguments,
            environment: [:],
            timeout: 5
        )
        guard result.succeeded else {
            if result.exitCode == Self.itemNotFoundExitCode { return nil }
            if isSharedCredential {
                AppLog.warn(.keychain, "shared keychain credential read failed (exit \(result.exitCode))")
                throw KeychainError.readFailed("")
            }
            // 잠김·거부 Keychain 진단용 로그 — caller가 `try?`로 nil 처리해도 여기서 기록 필수.
            AppLog.warn(.keychain, "keychain read failed (exit \(result.exitCode))")
            throw KeychainError.readFailed(result.stderr)
        }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if isSharedCredential, value.isEmpty {
            AppLog.warn(.keychain, "shared keychain credential is empty")
            throw KeychainError.invalidData
        }
        return value.isEmpty ? nil : value
    }

    func writeGenericPassword(service: String, value: String) throws {
        try writePassword(service: service, account: nil, value: value)
    }

    func writeCLISharedPassword(service: String, value: String, forCurrentUser: Bool) throws {
        try writePassword(
            service: service,
            account: forCurrentUser ? currentUserAccount() : nil,
            value: value,
            writer: sharedPasswordWriter
        )
    }

    func deleteGenericPassword(service: String) throws {
        try deletePassword(arguments: ["delete-generic-password", "-s", service])
    }

    func deleteGenericPasswordForCurrentUser(service: String) throws {
        try deletePassword(arguments: ["delete-generic-password", "-s", service, "-a", currentUserAccount()])
    }

    private func deletePassword(arguments: [String]) throws {
        // `security`는 호출당 한 항목만 삭제하므로 지정한 범위에 일치하는 항목이 없어질 때까지 반복.
        for _ in 0..<8 {
            let result = try processRunner.run(
                executable: "/usr/bin/security",
                arguments: arguments,
                environment: [:],
                timeout: 5
            )
            if result.exitCode == Self.itemNotFoundExitCode { return }
            if result.succeeded { continue }
            // 서비스명 로깅 금지 — account-vault 서비스명에 profile id 포함.
            AppLog.warn(.keychain, "keychain delete failed (exit \(result.exitCode))")
            throw KeychainError.deleteFailed("exit \(result.exitCode)")
        }
        AppLog.warn(.keychain, "keychain delete did not converge")
        throw KeychainError.deleteFailed("did not converge")
    }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        try writePassword(service: service, account: currentUserAccount(), value: value)
    }

    private func writePassword(
        service: String,
        account: String?,
        value: String,
        writer: (any GenericPasswordWriting)? = nil
    ) throws {
        do {
            try (writer ?? passwordWriter).write(
                service: service,
                account: account,
                value: Data(value.utf8)
            )
        } catch let error as KeychainError {
            throw error
        } catch let error as GenericPasswordWriteError {
            throw KeychainError.nativeWriteFailed(error)
        } catch {
            throw KeychainError.writeFailed("")
        }
    }

    private func currentUserAccount() -> String {
        ProcessInfo.processInfo.environment["USER"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? NSUserName()
    }
}

enum KeychainError: Error, LocalizedError {
    case accessBusy
    case invalidData
    case writeFailed(String)
    case nativeWriteFailed(GenericPasswordWriteError)
    case toolInputLimitExceeded
    case toolWriteFailed(exitCode: Int32)
    case invalidItemName
    case readFailed(String)
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessBusy:
            return "Keychain is busy. Respond to the open Keychain dialog, then try again."
        case .invalidData:
            return "The saved Keychain data is invalid."
        case .writeFailed(let message):
            return message.isEmpty ? "Keychain write failed." : message
        case .nativeWriteFailed(let error):
            return error.localizedDescription
        case .toolInputLimitExceeded:
            return "The credential exceeds the Keychain tool's input limit; the stored credential was not changed."
        case .toolWriteFailed(let exitCode):
            return "Keychain write failed (exit \(exitCode))."
        case .invalidItemName:
            return "Keychain item names contain unsupported control characters."
        case .readFailed(let message):
            return message.isEmpty ? "Keychain read failed." : message
        case .deleteFailed(let message):
            return message.isEmpty ? "Keychain delete failed." : message
        }
    }
}

func expandHome(_ path: String) -> String {
    guard path == "~" || path.hasPrefix("~/") else { return path }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path == "~" { return home }
    return home + String(path.dropFirst())
}
