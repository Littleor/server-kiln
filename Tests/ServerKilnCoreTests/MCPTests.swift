import Foundation
import XCTest
@testable import ServerKilnCore

#if os(macOS)
final class MCPSubscriptionTests: XCTestCase {
    let id = UUID()
    let instance = UUID()
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func state(_ activity: ServerActivity = .idle, seconds: Double = 0, instance: UUID? = nil) -> MCPState {
        let date = start.addingTimeInterval(seconds)
        let snapshot = ServerSnapshot(system: SystemStat(), hasNvidiaSMI: true,
                                      gpus: [GPUStat(index: 0, uuid: "GPU-test", name: "test", utilization: 0,
                                                     memoryUsedMiB: 0, memoryTotalMiB: 100)], tasks: [], fetchedAt: date)
        return MCPState(instanceID: instance ?? self.instance, updatedAt: date, interval: 10, servers: [
            .init(config: ServerConfig(id: id, name: "test", target: "test"), activity: activity,
                  snapshot: snapshot, error: activity == .offline ? "offline" : nil, sampledAt: date, attemptedAt: date)
        ])
    }

    func add(_ subscriptions: inout MCPSubscriptions, condition: MCPSubscriptions.Condition = .idle,
             hold: Double = 0, once: Bool = true, expires: Double = 300) throws -> MCPSubscriptions.Watch {
        try subscriptions.add(server: state().servers[0], condition: condition, holdSeconds: hold,
                              once: once, expiresIn: expires, now: start)
    }

    func testAlreadySatisfiedOnceAndReplay() throws {
        var subscriptions = MCPSubscriptions()
        let watch = try add(&subscriptions)
        XCTAssertEqual(subscriptions.observe(state(), now: start).count, 1)
        XCTAssertTrue(subscriptions.observe(state(seconds: 10), now: start.addingTimeInterval(10)).isEmpty)
        XCTAssertEqual(subscriptions.watches[watch.id]?.status, "triggered")
        XCTAssertEqual(subscriptions.events.first?.watchID, watch.id)
        XCTAssertEqual(subscriptions.events.first?.cursor, 1)
    }

    func testCachedSampleCannotSatisfyHeldCondition() throws {
        var subscriptions = MCPSubscriptions()
        _ = try add(&subscriptions, hold: 30)
        XCTAssertTrue(subscriptions.observe(state(), now: start).isEmpty)
        XCTAssertTrue(subscriptions.observe(state(), now: start.addingTimeInterval(40)).isEmpty)
        XCTAssertEqual(subscriptions.observe(state(seconds: 40), now: start.addingTimeInterval(40)).count, 1)
    }

    func testStaleDataAndCollectorRestartBreakHold() throws {
        var subscriptions = MCPSubscriptions()
        _ = try add(&subscriptions, hold: 30)
        _ = subscriptions.observe(state(), now: start)
        XCTAssertTrue(subscriptions.observe(state(), now: start.addingTimeInterval(61)).isEmpty)
        XCTAssertTrue(subscriptions.observe(state(seconds: 65), now: start.addingTimeInterval(65)).isEmpty)
        XCTAssertTrue(subscriptions.observe(state(seconds: 90, instance: UUID()), now: start.addingTimeInterval(90)).isEmpty)
    }

    func testDisconnectCannotLookLikeIdleAndRecurringWatchRearms() throws {
        var subscriptions = MCPSubscriptions()
        _ = try add(&subscriptions, once: false)
        XCTAssertEqual(subscriptions.observe(state(), now: start).count, 1)
        XCTAssertTrue(subscriptions.observe(state(seconds: 10), now: start.addingTimeInterval(10)).isEmpty)
        _ = subscriptions.observe(state(.offline, seconds: 20), now: start.addingTimeInterval(20))
        XCTAssertEqual(subscriptions.observe(state(seconds: 30), now: start.addingTimeInterval(30)).count, 1)
        XCTAssertEqual(subscriptions.cursor, 2)
    }

    func testExpiryCancelAndDuplicateRegistration() throws {
        var subscriptions = MCPSubscriptions()
        let watch = try add(&subscriptions, hold: 10, expires: 5)
        XCTAssertEqual(try add(&subscriptions, hold: 10, expires: 5).id, watch.id)
        XCTAssertTrue(subscriptions.observe(state(seconds: 5), now: start.addingTimeInterval(5)).isEmpty)
        XCTAssertEqual(subscriptions.watches[watch.id]?.status, "expired")
        XCTAssertTrue(subscriptions.remove(watch.id))
        XCTAssertFalse(subscriptions.remove(watch.id))
        XCTAssertTrue(subscriptions.observe(state(seconds: 10), now: start.addingTimeInterval(10)).isEmpty)
    }

    func testExpiryDoesNotDependOnCollectorAvailability() throws {
        var subscriptions = MCPSubscriptions()
        let watch = try add(&subscriptions, condition: .busy, expires: 5)
        subscriptions.interrupt()
        subscriptions.expire(at: start.addingTimeInterval(5))
        XCTAssertEqual(subscriptions.watches[watch.id]?.status, "expired")
    }

    func testResetRequiredBlocksIdleUntilRecovery() throws {
        var subscriptions = MCPSubscriptions()
        _ = try add(&subscriptions)
        var broken = state()
        let snapshot = SnapshotParser.parse("""
        @@GPU
        0, GPU-a, NVIDIA A100, [GPU requires reset], 0, 81920, [N/A], [N/A], [N/A]
        """)
        broken.servers[0].snapshot = snapshot
        broken.servers[0].activity = BusyPolicy().activity(snapshot)
        XCTAssertTrue(subscriptions.observe(broken, now: start).isEmpty)
        XCTAssertEqual(subscriptions.observe(state(seconds: 10), now: start.addingTimeInterval(10)).count, 1)
    }

    func testUnavailableGPUDataNeverSatisfiesIdle() throws {
        var subscriptions = MCPSubscriptions()
        _ = try add(&subscriptions)
        var broken = state()
        broken.servers[0].snapshot?.gpuError = "nvidia-smi failed"
        XCTAssertTrue(subscriptions.observe(broken, now: start).isEmpty)
        broken.servers[0].config.enabled = false
        XCTAssertThrowsError(try subscriptions.add(server: broken.servers[0], condition: .online, holdSeconds: 0,
                                                   once: true, expiresIn: 60, now: start))
    }
}

final class MCPProtocolTests: XCTestCase {
    var directory: URL!
    var stateURL: URL { directory.appendingPathComponent("mcp-state.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("serverkiln-mcp-\(UUID())")
        try fixture().save(to: stateURL)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func fixture() -> MCPState {
        let now = Date()
        let snap = ServerSnapshot(system: SystemStat(), hasNvidiaSMI: true,
                                  gpus: [GPUStat(index: 0, uuid: "test", name: "test", utilization: 0,
                                                 memoryUsedMiB: 0, memoryTotalMiB: 100)], tasks: [])
        return MCPState(instanceID: UUID(), interval: 30, servers: [
            .init(config: ServerConfig(name: "test", target: "test"), activity: .idle, snapshot: snap,
                  error: nil, sampledAt: now, attemptedAt: now)
        ])
    }

    func request(_ server: ServerKilnMCP, id: Int, method: String = "tools/call", params: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        await server.receive(String(decoding: data, as: UTF8.self))
    }

    private func connect(_ server: ServerKilnMCP, _ sink: MCPTestOutput) async throws -> [String: Any] {
        try await request(server, id: 1, method: "initialize", params: ["protocolVersion": "2025-11-25", "capabilities": [:],
                                                                      "clientInfo": ["name": "test", "version": "1"]])
        let response = try await sink.response(1)
        await server.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        return response
    }

    func testPrivateStateAndDeadCollector() throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try MCPState.load(from: stateURL).servers.first?.config.name, "test")
        var dead = fixture()
        dead.processID = -1
        try dead.save(to: stateURL)
        XCTAssertThrowsError(try MCPState.load(from: stateURL))
    }

    func testRoundTripReplayValidationAndCancellation() async throws {
        let sink = MCPTestOutput()
        let server = ServerKilnMCP(stateURL: stateURL, output: sink.append)
        let initResponse = try await connect(server, sink)
        let capabilities = (initResponse["result"] as? [String: Any])?["capabilities"] as? [String: Any]
        XCTAssertNil(capabilities?["experimental"])
        try await request(server, id: 2, method: "tools/list", params: [:])
        let tools = (try await sink.response(2)["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.count, 6)
        try await request(server, id: 3, params: ["name": "watch_server", "arguments": ["server": "test", "condition": "idle"]])
        let watch = try await sink.content(3)
        XCTAssertEqual(watch["delivery"] as? String, "wait_for_events_required")
        try await request(server, id: 4, params: ["name": "wait_for_events", "arguments": ["timeout_seconds": 0]])
        let events = try await sink.content(4)
        XCTAssertEqual((events["events"] as? [[String: Any]])?.count, 1)
        try await request(server, id: 5, params: ["name": "wait_for_events", "arguments": ["timeout_seconds": 0]])
        let replay = try await sink.content(5)
        XCTAssertEqual((replay["events"] as? [[String: Any]])?.first?["id"] as? String,
                       (events["events"] as? [[String: Any]])?.first?["id"] as? String)
        try await request(server, id: 6, params: ["name": "watch_server", "arguments": ["server": "test", "condition": "busy", "once": "false"]])
        let invalid = try await sink.response(6)
        XCTAssertEqual((invalid["result"] as? [String: Any])?["isError"] as? Bool, true)
        try await request(server, id: 7, params: ["name": "watch_server", "arguments": ["server": "test", "condition": "busy"]])
        _ = try await sink.response(7)
        try await request(server, id: 8, params: ["name": "wait_for_events", "arguments": ["after_cursor": 1, "timeout_seconds": 30]])
        // Other RPCs must continue while a wait is suspended.
        try await request(server, id: 9, method: "ping", params: [:])
        _ = try await sink.response(9)
        await server.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":8}}"#)
        let cancelled = try await sink.response(8)
        XCTAssertEqual((cancelled["error"] as? [String: Any])?["code"] as? Int, -32800)
        await server.shutdown()
    }

    func testChannelIsOptInAndEmitsEvent() async throws {
        let sink = MCPTestOutput()
        let server = ServerKilnMCP(stateURL: stateURL, channel: true, output: sink.append)
        let initialization = try await connect(server, sink)
        let capabilities = (initialization["result"] as? [String: Any])?["capabilities"] as? [String: Any]
        XCTAssertNotNil((capabilities?["experimental"] as? [String: Any])?["claude/channel"])
        try await request(server, id: 2, params: ["name": "watch_server", "arguments": ["server": "test", "condition": "idle"]])
        _ = try await sink.response(2)
        XCTAssertEqual(sink.messages.filter { $0["method"] as? String == "notifications/claude/channel" }.count, 1)
        await server.shutdown()
    }

    func testMissingCollectorIsExplicitToolError() async throws {
        try FileManager.default.removeItem(at: stateURL)
        let sink = MCPTestOutput()
        let server = ServerKilnMCP(stateURL: stateURL, output: sink.append)
        _ = try await connect(server, sink)
        try await request(server, id: 2, params: ["name": "list_servers"])
        let unavailable = try await sink.response(2)
        XCTAssertEqual((unavailable["result"] as? [String: Any])?["isError"] as? Bool, true)
        await server.shutdown()
    }
}

private final class MCPTestOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[String: Any]] = []
    var messages: [[String: Any]] { lock.withLock { stored } }

    func append(_ data: Data) {
        if let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.withLock { stored.append(message) }
        }
    }

    func response(_ id: Int) async throws -> [String: Any] {
        for _ in 0..<500 {
            if let message = messages.first(where: { $0["id"] as? Int == id }) { return message }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw MCPFailure("Timed out waiting for RPC response \(id)")
    }

    func content(_ id: Int) async throws -> [String: Any] {
        let reply = try await response(id)
        return (reply["result"] as? [String: Any])?["structuredContent"] as? [String: Any] ?? [:]
    }
}
#endif
