import Darwin
import XCTest

@testable import Egasu

final class JSONLScanCachePruneTests: XCTestCase {
    private var base: URL!
    private var persistence: JSONLScanCachePersistence!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("EgasuCachePruneTests-\(UUID().uuidString)", isDirectory: true)
        persistence = JSONLScanCachePersistence(
            namespace: "test",
            schemaVersion: 1,
            directory: base.appendingPathComponent("cache")
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    func testPruneKeepsAnIdentityUsedAfterItWasListed() async throws {
        let used = try makeStaleIdentity("used")
        let unused = try makeStaleIdentity("unused")
        let usedName = used.lastPathComponent

        // 목록 조회 뒤 잠금 전에 다른 조회가 사용을 표시한 경우.
        await JSONLScanCacheWriter().pruneStaleIdentities(
            persistence: persistence,
            before: cutoff,
            beforeLockedCheckForTesting: { directory in
                guard directory.lastPathComponent == usedName else { return }
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
            }
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: used.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
        // 다른 프로세스가 쥔 잠금이 깨지지 않도록 잠금 파일은 남김.
        let unusedLock = JSONLScanCachePaths.lockURL(persistence: persistence, identity: "unused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unusedLock.path))
    }

    func testPruneSkipsAnIdentityLockedByAnotherReader() async throws {
        let locked = try makeStaleIdentity("locked")
        let lockURL = JSONLScanCachePaths.lockURL(persistence: persistence, identity: "locked")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_SH), 0)

        await JSONLScanCacheWriter().pruneStaleIdentities(persistence: persistence, before: cutoff)

        XCTAssertTrue(FileManager.default.fileExists(atPath: locked.path))
    }

    private var cutoff: Date {
        Date().addingTimeInterval(-JSONLScanCachePaths.staleIdentityRetention)
    }

    private func makeStaleIdentity(_ identity: String) throws -> URL {
        let directory = JSONLScanCachePaths.identityDirectory(persistence: persistence, identity: identity)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-JSONLScanCachePaths.staleIdentityRetention - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: directory.path)
        return directory
    }
}
