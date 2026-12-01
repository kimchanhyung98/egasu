import Darwin
import Foundation

/// 같은 번들의 동시 실행을 커널 잠금으로 차단.
/// 잠금 소유 프로세스가 비정상 종료되어도 커널이 해제하므로 남은 잠금 파일은 재실행을 막지 않음.
enum SingleInstanceLock {
    enum Acquisition {
        case acquired(Token)
        case alreadyRunning
        case failed(String)
    }

    /// 파일 디스크립터를 열어 잠금 유지 — 토큰 해제 시 잠금과 디스크립터 함께 해제.
    final class Token: Sendable {
        private let fd: CInt

        fileprivate init(fd: CInt) {
            self.fd = fd
        }

        deinit {
            flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
    }

    /// 구버전과 같은 `Application Support/OpenUsage/<bundle id>.lock` 잠금 — 저장 폴더 이전 대상에서 제외.
    static func acquire(bundleIdentifier: String, applicationSupportRoot: URL? = nil) -> Acquisition {
        guard
            let appSupport = applicationSupportRoot
                ?? FileManager.default.urls(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask
                ).first
        else {
            return .failed("Application Support directory unavailable")
        }
        let lockURL =
            appSupport
            .appendingPathComponent(StorageNamespace.legacyName, isDirectory: true)
            .appendingPathComponent("\(bundleIdentifier).lock")
        return acquire(at: lockURL)
    }

    /// 지정한 파일에 비차단 잠금 시도 — 성공한 잠금은 반환 토큰이 소유.
    static func acquire(at lockURL: URL) -> Acquisition {
        do {
            try FileManager.default.createDirectory(
                at: lockURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return .failed(error.localizedDescription)
        }

        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            return .failed(String(cString: strerror(errno)))
        }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let lockError = errno
            Darwin.close(fd)
            return lockError == EWOULDBLOCK ? .alreadyRunning : .failed(String(cString: strerror(lockError)))
        }

        return .acquired(Token(fd: fd))
    }
}
