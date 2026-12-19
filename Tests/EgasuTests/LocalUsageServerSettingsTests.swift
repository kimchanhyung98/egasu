import Network
import XCTest

@testable import Egasu

@MainActor
final class LocalUsageServerSettingsTests: XCTestCase {
    func testDefaultsOffAndRestoresTheSavedChoiceOnRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = server(defaults)
        first.start()
        XCTAssertFalse(first.isEnabled)
        XCTAssertNil(first.boundPort)
        first.isEnabled = true
        first.isEnabled = false
        let restored = LocalUsageServer(defaults: defaults, labsAvailable: true, port: 0) {
            .init(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
        defer { restored.isEnabled = false }
        restored.start()
        XCTAssertFalse(restored.isEnabled)
        XCTAssertNil(restored.boundPort)
        restored.isEnabled = true
        try await waitFor { restored.boundPort != nil }
        let port = try XCTUnwrap(restored.boundPort)
        let request = "GET /v1/usage HTTP/1.1\r\nHost: localhost:"
        XCTAssertEqual(restored.route(head: request + "\(port)\r\n").status, 200)
        XCTAssertEqual(restored.route(head: request + "0\r\n").status, 400)
        XCTAssertTrue(server(defaults).isEnabled)
        XCTAssertFalse(restored.listenFailed)
    }

    func testLabsRequiredAtLaunchAndAfterBetaChanges() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "localHTTPAPIEnabled")
        let api = LocalUsageServer(defaults: defaults, labsAvailable: false, port: 0) {
            .init(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
        api.start()
        api.isEnabled = true
        XCTAssertFalse(api.isEnabled)
        XCTAssertNil(api.boundPort)
        api.setLabsAvailable(true)
        XCTAssertFalse(api.isEnabled)
        XCTAssertFalse(server(defaults).isEnabled)
    }

    func testOptOutClosesIncompleteRequestWithoutReadingUsageAndAllowsRestart() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = server(defaults)
        defer { server.isEnabled = false }
        server.isEnabled = true
        try await waitFor { server.boundPort != nil }
        let port = try XCTUnwrap(server.boundPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        connection.start(queue: .global())
        connection.send(content: Data("GET /v1/limits HTTP/1.1\r\n".utf8), completion: .idempotent)
        let closed = XCTestExpectation(description: "No response after opt-out")
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, complete, error in
            XCTAssertTrue(bytes?.isEmpty ?? true)
            XCTAssertTrue(complete || error != nil)
            closed.fulfill()
        }
        try await waitFor { server.activeConnectionCount == 1 }
        server.setLabsAvailable(false)
        XCTAssertFalse(server.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: "localHTTPAPIEnabled"))
        server.setLabsAvailable(true)
        XCTAssertFalse(server.isEnabled)
        XCTAssertNil(server.boundPort)
        XCTAssertEqual(server.activeConnectionCount, 0)
        server.isEnabled = true
        try await waitFor { server.boundPort != nil }
        let outcome = await XCTWaiter.fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(server.activeConnectionCount, 0)
    }

    func testBusyResponseClosesOnlyTheExcessConnection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = server(defaults)
        defer { server.isEnabled = false }
        server.isEnabled = true
        try await waitFor { server.boundPort != nil }
        let port = try XCTUnwrap(server.boundPort.flatMap(NWEndpoint.Port.init(rawValue:)))
        let clients = (0..<16).map { _ in NWConnection(host: "127.0.0.1", port: port, using: .tcp) }
        defer { for client in clients { client.cancel() } }
        for client in clients {
            client.start(queue: .global())
            client.send(content: Data("GET /v1/limits HTTP/1.1\r\n".utf8), completion: .idempotent)
        }
        try await waitFor { server.activeConnectionCount == clients.count }

        let extra = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { extra.cancel() }
        extra.start(queue: .global())
        let expected = LocalUsageServer.serializedResponse(LocalUsageAPI.busy)
        let busy = XCTestExpectation(description: "HTTP 503")
        extra.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) { data, _, _, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, expected)
            busy.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [busy], timeout: 3)
        XCTAssertEqual(result, .completed)
        try await waitFor { server.activeConnectionCount == clients.count }
        for client in clients { client.cancel() }
        try await waitFor { server.activeConnectionCount == 0 }
    }

    func testListenerConflictIsVisibleAndCanBeRetried() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = server(defaults)
        defer { owner.isEnabled = false }
        owner.isEnabled = true
        try await waitFor { owner.boundPort != nil }
        let port = try XCTUnwrap(owner.boundPort)
        let other = LocalUsageServer(defaults: defaults, labsAvailable: true, port: port) {
            XCTFail("No usage should be read")
            return .init(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
        defer { other.isEnabled = false }
        other.start()
        try await waitFor { other.listenFailed }
        XCTAssertNil(other.boundPort)
        owner.isEnabled = false
        try await waitFor {
            if other.listenFailed {
                other.isEnabled = false
                other.isEnabled = true
            }
            return other.boundPort == port
        }
        XCTAssertFalse(other.listenFailed)
    }

    private func server(_ defaults: UserDefaults) -> LocalUsageServer {
        LocalUsageServer(defaults: defaults, labsAvailable: true, port: 0) {
            XCTFail("No usage should be read")
            return .init(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
