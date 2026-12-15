import Foundation

/// 기록 타입과 무관한 JSONL 파일 탐색과 조회 기간 계산.
enum JSONLScanning {
    /// 빈 행을 생략하고 마지막 무개행 행까지 순차 제공 — 전체 행 배열과 Swift 바이트별 순회 생략.
    static func lines(in data: Data) -> some Sequence<Data> {
        let newline = Data([0x0A])
        return sequence(state: data.startIndex) { start in
            while start < data.endIndex {
                let end = data.range(of: newline, in: start..<data.endIndex)?.lowerBound ?? data.endIndex
                let lower = start
                start = end < data.endIndex ? end + 1 : data.endIndex
                if lower < end { return data[lower..<end] }
            }
            return nil
        }
    }

    /// 파일 전체 읽기. 읽을 수 없으면 오류.
    static func contents(atPath path: String) throws -> Data {
        guard let data = FileManager.default.contents(atPath: path) else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    /// 파일을 블록 단위로 읽어 `lines(in:)`과 같은 행 전달 — 파일 전체를 메모리에 올리지 않음.
    /// 읽기 오류는 그대로 전달. 호출자는 이미 받은 행의 처리 결과를 폐기.
    static func forEachLine(
        inFileAt path: String,
        blockSize: Int = 8 * 1024 * 1024,
        _ visit: (Data) throws -> Void
    ) throws {
        precondition(blockSize > 0)
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let newline = Data([0x0A])
        var pending = Data()
        // 읽은 블록이 autorelease 객체로 남아 파일 끝까지 쌓이지 않게 블록마다 해제.
        while let block = try autoreleasepool(invoking: { try handle.read(upToCount: blockSize) }), !block.isEmpty {
            var start = block.startIndex
            while let end = block.range(of: newline, in: start..<block.endIndex)?.lowerBound {
                if !pending.isEmpty {
                    pending.append(block[start..<end])
                    try visit(pending)
                    pending = Data()
                } else if start < end {
                    try visit(block[start..<end])
                }
                start = end + 1
            }
            pending.append(block[start..<block.endIndex])
        }
        if !pending.isEmpty { try visit(pending) }
    }

    /// `"type":"<이름>"` 표시 포함 여부를 한 번의 순회로 확인.
    /// 모든 표시가 `"type":"`로 시작하므로 그 위치마다 이름을 비교한 결과는 표시별 `Data.range(of:)` 검색과 같음.
    struct TypeMarkers: Sendable {
        private static let prefix = Data(#""type":""#.utf8)
        private let names: [Data]

        init(_ names: [String]) {
            self.names = names.map { Data(($0 + "\"").utf8) }
        }

        func matches(_ line: Data) -> Bool {
            var start = line.startIndex
            while let found = line.range(of: Self.prefix, in: start..<line.endIndex) {
                let nameStart = found.upperBound
                for name in names
                where line.endIndex - nameStart >= name.count && line[nameStart..<nameStart + name.count] == name {
                    return true
                }
                // 표시끼리 겹칠 수 있는 길이는 따옴표 1바이트뿐이라 다음 바이트부터 다시 검색.
                start = found.lowerBound + 1
            }
            return false
        }
    }

    /// 발견한 로그 경로와 파싱 캐시 검증용 파일 정보.
    struct DiscoveredFile: Sendable {
        var path: String
        var size: Int
        var mtime: Date
        var discoveredPath: String? = nil
    }

    /// 현재 날짜에서 `daysBack`일 전 자정을 조회 시작 시각으로 사용.
    static func sinceDate(daysBack: Int, now: Date) -> Date {
        let shifted = Calendar.current.date(byAdding: .day, value: -daysBack, to: now) ?? now
        return Calendar.current.startOfDay(for: shifted)
    }

    /// 하위 JSONL 파일을 경로순으로 탐색. 탐색 실패 시 빈 배열 반환.
    static func jsonlFiles(under dir: URL) -> [DiscoveredFile] {
        // 심볼릭 링크 루트도 열거할 수 있도록 실제 경로로 변환.
        let dir = dir.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard
            let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: keys,
                options: []
            )
        else { return [] }
        var files: [DiscoveredFile] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl",
                let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isRegularFile == true
            else { continue }
            files.append(
                DiscoveredFile(
                    path: url.path,
                    size: values.fileSize ?? 0,
                    mtime: values.contentModificationDate ?? .distantPast
                )
            )
        }
        return files.sorted { $0.path < $1.path }
    }
}
