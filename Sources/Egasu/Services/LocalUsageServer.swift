import Foundation
import Network
import Observation

/// 로컬 사용량 API — 설정을 켠 동안 루프백에서만 수신. 동시 요청 최대 16개.
@MainActor
@Observable
final class LocalUsageServer {
    static let port: UInt16 = 6736
    private static let maxConcurrentConnections = 16
    private static let headLimit = 8192

    private let state: @MainActor () -> LocalUsageAPI.State
    private let queue = DispatchQueue(label: "egasu.local-api")
    private let defaults: UserDefaults
    private static let enabledKey = "localHTTPAPIEnabled"
    private let requestedPort: UInt16
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var connections: [ObjectIdentifier: NWConnection] = [:]
    private(set) var listenFailed = false
    private(set) var boundPort: UInt16?
    var activeConnectionCount: Int { connections.count }

    private var labsAvailable: Bool
    private var storedEnabled: Bool

    var isEnabled: Bool {
        get { storedEnabled }
        set {
            guard !newValue || labsAvailable, newValue != storedEnabled else { return }
            storedEnabled = newValue
            defaults.set(newValue, forKey: Self.enabledKey)
            if newValue { start() } else { stop() }
        }
    }

    init(
        defaults: UserDefaults = .standard,
        labsAvailable: Bool,
        port: UInt16 = LocalUsageServer.port,
        state: @escaping @MainActor () -> LocalUsageAPI.State
    ) {
        self.defaults = defaults
        self.requestedPort = port
        self.state = state
        self.labsAvailable = labsAvailable
        storedEnabled = defaults.bool(forKey: Self.enabledKey)
        if !labsAvailable { isEnabled = false }
    }

    func setLabsAvailable(_ available: Bool) {
        labsAvailable = available
        if !available { isEnabled = false }
    }

    /// 이전 수신기에서 대기하던 요청은 다시 켠 뒤에도 처리하지 않음.
    private func stop() {
        listener?.cancel()
        listener = nil
        boundPort = nil
        listenFailed = false
        for connection in connections.values { connection.forceCancel() }
        connections.removeAll()
    }

    func start() {
        guard isEnabled, listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: requestedPort)!
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            listenFailed = true
            AppDiagnostics.failure(
                .localAPIListen,
                error: error,
                localContext: "Local API listener could not be created"
            )
            return
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor [weak self, weak listener] in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    boundPort = listener.port?.rawValue
                    AppDiagnostics.record(.localAPIListen, result: .success)
                case .failed(let error):
                    boundPort = nil
                    listenFailed = true
                    AppDiagnostics.failure(.localAPIListen, error: error, localContext: "Local API listener failed")
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor [weak self, weak listener] in
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connections[ObjectIdentifier(connection)] = connection
        guard activeConnectionCount <= Self.maxConcurrentConnections else {
            AppDiagnostics.record(.localAPIRequest, result: .failure, category: .rateLimited)
            finish(connection, with: LocalUsageAPI.busy)
            return
        }
        receiveHead(connection, buffered: Data())
    }

    /// 요청 head 끝(`\r\n\r\n`)까지 read — GET/OPTIONS body는 무관, router는 head만 필요.
    private func receiveHead(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) {
            [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, connections[ObjectIdentifier(connection)] != nil else {
                    connection.cancel()
                    return
                }
                var buffered = buffered
                if let data {
                    buffered.append(data)
                }
                if let headEnd = buffered.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(data: buffered[..<headEnd.lowerBound], encoding: .utf8) ?? ""
                    self.finish(connection, with: self.route(head: head))
                } else if error != nil || isComplete || buffered.count >= Self.headLimit {
                    if let error { Self.recordTransportFailure(error) }
                    self.finish(connection, with: nil)
                } else {
                    self.receiveHead(connection, buffered: buffered)
                }
            }
        }
    }

    nonisolated static func recordTransportFailure(_ error: NWError) {
        switch error {
        case .posix(.ECONNRESET), .posix(.EPIPE):
            AppDiagnostics.record(.localAPIRequest, result: .cancelled)
        default:
            AppDiagnostics.failure(.localAPIRequest, error: error)
        }
    }

    /// 로컬 Host와 Origin 부재를 확인한 뒤 계정명을 제거한 조회 상태만 응답.
    func route(head: String) -> LocalUsageAPI.Response {
        guard let request = Self.parseRequestHead(head),
            Self.isAllowedHost(request.headers["host"], port: boundPort ?? requestedPort)
        else {
            AppDiagnostics.record(.localAPIRequest, result: .failure, category: .http4xx)
            return LocalUsageAPI.badRequest
        }
        guard request.headers["origin"] == nil else {
            AppDiagnostics.record(.localAPIRequest, result: .failure, category: .permission)
            return LocalUsageAPI.forbidden
        }
        let method = request.method
        let path = request.path
        // 외부 입력은 고정 route·method 분류만 기록 — 계정 경로·쿼리·임의 문자열 제외.
        AppLog.debug(.localAPI, "\(Self.logMethod(method)) \(Self.logRoute(path))")
        return LocalUsageAPI.respond(
            method: method,
            path: path,
            state: state().redactingAccountNamesForLocalWire()
        )
    }

    private nonisolated static func logMethod(_ method: String) -> String {
        method == "GET" ? method : "other"
    }

    private nonisolated static func logRoute(_ path: String) -> String {
        let route =
            path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        for base in ["/v1/limits", "/v1/usage"] {
            if route == base { return base }
            if route.hasPrefix(base + "/") { return base + "/provider" }
        }
        return "unknown"
    }

    /// HTTP request line을 `(method, path)`로 파싱 — 부재 시 빈 method와 기본 경로 반환.
    /// 빈 request line은 호출부의 request head 검증에서 `400`으로 거부.
    nonisolated static func parseRequestLine(_ head: String) -> (method: String, path: String) {
        guard let requestLine = head.split(separator: "\r\n", maxSplits: 1).first else {
            return ("", "/")
        }
        let parts = requestLine.split(separator: " ")
        let method = parts.indices.contains(0) ? String(parts[0]) : ""
        let path = parts.indices.contains(1) ? String(parts[1]) : "/"
        return (method, path)
    }

    struct RequestHead: Equatable, Sendable {
        var method: String
        var path: String
        var headers: [String: [String]]
    }

    /// 중복 헤더를 보존해 Host 검증에서 여러 값을 거부할 수 있도록 파싱.
    nonisolated static func parseRequestHead(_ head: String) -> RequestHead? {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { return nil }
        let (method, path) = parseRequestLine(first)
        guard !method.isEmpty else { return nil }

        var headers: [String: [String]] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let separator = line.firstIndex(of: ":") else { return nil }
            let name = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { return nil }
            let value = line[line.index(after: separator)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            headers[name, default: []].append(value)
        }
        return RequestHead(method: method, path: path, headers: headers)
    }

    nonisolated static func isAllowedHost(_ values: [String]?, port: UInt16) -> Bool {
        guard let values, values.count == 1 else { return false }
        switch values[0].lowercased() {
        case "127.0.0.1", "127.0.0.1:\(port)", "localhost", "localhost:\(port)":
            return true
        default:
            return false
        }
    }

    private func finish(_ connection: NWConnection, with response: LocalUsageAPI.Response?) {
        if let response {
            Self.send(response, over: connection) { [weak self] in
                Task { @MainActor [weak self] in self?.connections[ObjectIdentifier(connection)] = nil }
            }
        } else {
            connections[ObjectIdentifier(connection)] = nil
            connection.cancel()
        }
    }

    nonisolated static func serializedResponse(_ response: LocalUsageAPI.Response) -> Data {
        let reason: String =
            switch response.status {
            case 200: "OK"
            case 204: "No Content"
            case 400: "Bad Request"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            case 503: "Service Unavailable"
            default: "OK"
            }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Connection: close\r\n"
        if let body = response.body {
            head += "Content-Type: application/json\r\n"
            head += "Content-Length: \(body.count)\r\n\r\n"
            return Data(head.utf8) + body
        } else {
            head += "Content-Length: 0\r\n\r\n"
            return Data(head.utf8)
        }
    }

    private nonisolated static func send(
        _ response: LocalUsageAPI.Response,
        over connection: NWConnection,
        completion: @escaping @Sendable () -> Void
    ) {
        connection.send(
            content: serializedResponse(response),
            completion: .contentProcessed { error in
                if let error { Self.recordTransportFailure(error) }
                connection.cancel()
                completion()
            }
        )
    }
}
