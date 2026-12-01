import Foundation
import Network
import XCTest

@testable import Egasu

@MainActor
final class ClaudeOAuthRedirectTests: XCTestCase {
    func testOAuthRequestsRejectRedirectsWithoutSendingCredentialsToDestination() async throws {
        let source = try await OAuthRedirectServer.start()
        let destination = try await OAuthRedirectServer.start()
        defer {
            source.stop()
            destination.stop()
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = ClaudeUsageClient(httpClient: OAuthSessionHTTPClient(session: session))
        let config = try config(baseURL: XCTUnwrap(source.baseURL))

        for status in [301, 302, 303, 307, 308] {
            for sameOrigin in [false, true] {
                let target = try XCTUnwrap(sameOrigin ? source.baseURL : destination.baseURL)
                    .appendingPathComponent("received")
                source.redirect(status: status, to: target)
                for operation in Operation.allCases {
                    let response = try await operation.send(client: client, config: config)
                    XCTAssertEqual(response.statusCode, status, "\(operation), sameOrigin=\(sameOrigin)")
                }
            }
        }

        XCTAssertEqual(source.requests.count, 30)
        XCTAssertFalse(source.requests.contains { $0.path == "/received" })
        XCTAssertTrue(destination.requests.isEmpty)
    }

    func testDirectOAuthResponsesKeepMethodsCredentialsAndScopes() async throws {
        let server = try await OAuthRedirectServer.start()
        defer { server.stop() }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = ClaudeUsageClient(httpClient: OAuthSessionHTTPClient(session: session))
        let config = try config(baseURL: XCTUnwrap(server.baseURL))

        for operation in Operation.allCases {
            let response = try await operation.send(client: client, config: config)
            XCTAssertEqual(response.statusCode, 200)
        }

        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET", "GET"])
        XCTAssertEqual(requests.map(\.path), ["/v1/oauth/token", "/api/oauth/usage", "/api/oauth/profile"])
        let body = try XCTUnwrap(requests.first?.body.data(using: .utf8))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(fields["refresh_token"], "fixture-refresh-token")
        XCTAssertEqual(fields["scope"], "user:profile")
        XCTAssertEqual(fields["client_id"], config.clientID)
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0.authorization == "Bearer fixture-access-token" })
    }

    func testOtherRequestsKeepDefaultRedirectBehavior() async throws {
        let source = try await OAuthRedirectServer.start()
        let destination = try await OAuthRedirectServer.start()
        defer {
            source.stop()
            destination.stop()
        }
        source.redirect(status: 307, to: try XCTUnwrap(destination.baseURL).appendingPathComponent("received"))
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let response = try await URLSessionHTTPClient().send(
            HTTPRequest(method: "GET", url: XCTUnwrap(source.baseURL).appendingPathComponent("public")),
            using: session
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(destination.requests.map(\.path), ["/received"])
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    private func config(baseURL: URL) throws -> ClaudeOAuthConfig {
        try ClaudeAuthStore(
            environment: FakeEnvironment(["CLAUDE_CODE_CUSTOM_OAUTH_URL": baseURL.absoluteString]),
            files: FakeFiles(),
            keychain: FakeKeychain()
        ).oauthConfig()
    }

    private enum Operation: CaseIterable {
        case refresh, usage, profile

        func send(client: ClaudeUsageClient, config: ClaudeOAuthConfig) async throws -> HTTPResponse {
            switch self {
            case .refresh:
                try await client.refreshToken("fixture-refresh-token", scopes: ["user:profile"], config: config)
            case .usage:
                try await client.fetchUsage(accessToken: "fixture-access-token", config: config)
            case .profile:
                try await client.fetchProfile(accessToken: "fixture-access-token", config: config)
            }
        }
    }
}

private struct OAuthSessionHTTPClient: HTTPClient {
    let session: URLSession

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await URLSessionHTTPClient().send(request, using: session)
    }
}

private final class OAuthRedirectServer: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        let authorization: String?
        let body: String
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "EgasuTests.OAuthRedirect")
    private let lock = NSLock()
    private var port: UInt16?
    private var failure: String?
    private var redirectStatus: Int?
    private var redirectURL: URL?
    private var received: [Request] = []
    private var connections: [NWConnection] = []

    var baseURL: URL? { lock.withLock { port.flatMap { URL(string: "http://127.0.0.1:\($0)") } } }
    var requests: [Request] { lock.withLock { received } }

    private init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: lock.withLock { port = listener.port?.rawValue }
            case .failed(let error): lock.withLock { failure = error.localizedDescription }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            lock.withLock { connections.append(connection) }
            connection.start(queue: queue)
            receive(connection, data: Data())
        }
    }

    static func start() async throws -> OAuthRedirectServer {
        let server = try OAuthRedirectServer()
        server.listener.start(queue: server.queue)
        let deadline = Date().addingTimeInterval(5)
        do {
            while server.baseURL == nil {
                let failure = server.lock.withLock { server.failure }
                guard failure == nil, Date() < deadline else {
                    throw NSError(
                        domain: "OAuthRedirectFixture",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: failure ?? "Listener startup timed out"]
                    )
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return server
        } catch {
            server.stop()
            throw error
        }
    }

    func redirect(status: Int, to url: URL) {
        lock.withLock {
            redirectStatus = status
            redirectURL = url
        }
    }

    func stop() {
        listener.cancel()
        let active = lock.withLock {
            let active = connections
            connections = []
            return active
        }
        for connection in active { connection.cancel() }
    }

    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
            guard let self else {
                connection.cancel()
                return
            }
            let received = data + (chunk ?? Data())
            guard let text = String(data: received, encoding: .utf8), let separator = text.range(of: "\r\n\r\n") else {
                if complete || error != nil { connection.cancel() } else { receive(connection, data: received) }
                return
            }
            let lines = text[..<separator.lowerBound].components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            let headers = Dictionary(
                lines.dropFirst().compactMap { line -> (String, String)? in
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    return (
                        String(line[..<colon]).lowercased(),
                        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    )
                },
                uniquingKeysWith: { _, new in new }
            )
            let body = String(text[separator.upperBound...])
            guard body.utf8.count >= Int(headers["content-length"] ?? "0") ?? 0 else {
                if complete || error != nil { connection.cancel() } else { receive(connection, data: received) }
                return
            }
            let request = Request(
                method: String(first[0]),
                path: String(first[1]),
                authorization: headers["authorization"],
                body: body
            )
            let redirect = lock.withLock {
                self.received.append(request)
                return (redirectStatus, redirectURL)
            }
            let status = request.path == "/received" ? 200 : (redirect.0 ?? 200)
            let location = status == 200 ? "" : "Location: \(redirect.1!.absoluteString)\r\n"
            let response =
                "HTTP/1.1 \(status) Fixture\r\n\(location)Content-Length: 2\r\nConnection: close\r\n\r\n{}"
            connection.send(
                content: Data(response.utf8),
                completion: .contentProcessed { _ in connection.cancel() }
            )
        }
    }
}
