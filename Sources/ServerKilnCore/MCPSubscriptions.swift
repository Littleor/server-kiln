import Foundation

#if os(macOS)
/// Session-scoped conditions. Polling the same cached sample never advances a hold.
struct MCPSubscriptions {
    enum Condition: String, CaseIterable, Codable {
        case idle, busy, offline, online
    }

    struct Watch: Codable {
        var id = UUID()
        var serverID: UUID
        var condition: Condition
        var holdSeconds: Double
        var once: Bool
        var createdAt: Date
        var expiresAt: Date
        var status = "waiting"
        var matchedSince: Date?
        var lastSample: Date?
        var latched = false
    }

    struct Event: Codable {
        var cursor: Int
        var id = UUID()
        var watchID: UUID
        var serverID: UUID
        var serverName: String
        var condition: Condition
        var observedAt: Date
        var message: String
    }

    private(set) var watches: [UUID: Watch] = [:]
    private(set) var events: [Event] = []
    private(set) var cursor = 0
    private var instanceID: UUID?

    mutating func add(server: MCPState.Server, condition: Condition, holdSeconds: Double, once: Bool,
                      expiresIn: Double, now: Date) throws -> Watch {
        guard server.config.enabled else { throw MCPFailure("Server is disabled in ServerKiln.") }
        guard !(condition == .idle || condition == .busy) || server.snapshot?.isGPUServer != false else {
            throw MCPFailure("GPU busy/idle conditions require a GPU server.")
        }
        // An agent retry must not accidentally register the same condition twice.
        if let existing = watches.values.first(where: {
            $0.serverID == server.config.id && $0.condition == condition && $0.holdSeconds == holdSeconds &&
            $0.once == once && $0.status == "waiting" && $0.expiresAt > now
        }) { return existing }
        watches = watches.filter { $0.value.expiresAt > now || $0.value.status == "triggered" }
        guard watches.count < 128 else { throw MCPFailure("At most 128 watches per MCP connection. Cancel old watches first.") }
        let watch = Watch(serverID: server.config.id, condition: condition, holdSeconds: holdSeconds,
                          once: once, createdAt: now, expiresAt: now.addingTimeInterval(expiresIn))
        watches[watch.id] = watch
        return watch
    }

    mutating func remove(_ id: UUID) -> Bool { watches.removeValue(forKey: id) != nil }

    mutating func expire(at now: Date) {
        for id in Array(watches.keys) where watches[id]?.status == "waiting" {
            if let expiry = watches[id]?.expiresAt, now >= expiry { watches[id]?.status = "expired" }
        }
    }

    mutating func interrupt() {
        for id in Array(watches.keys) {
            watches[id]?.matchedSince = nil
            watches[id]?.lastSample = nil
        }
    }

    @discardableResult
    mutating func observe(_ state: MCPState, now: Date) -> [Event] {
        if instanceID != state.instanceID {
            interrupt()
            instanceID = state.instanceID
        }
        var emitted: [Event] = []
        let servers = Dictionary(uniqueKeysWithValues: state.servers.map { ($0.config.id, $0) })
        for id in Array(watches.keys) {
            guard var watch = watches[id], watch.status == "waiting" else { continue }
            defer { watches[id] = watch }
            guard now < watch.expiresAt else {
                watch.status = "expired"
                continue
            }
            guard let server = servers[watch.serverID], server.isFresh(at: now, interval: state.interval),
                  let activity = server.activity else {
                watch.matchedSince = nil
                watch.lastSample = nil
                continue
            }
            let sample = activity == .offline ? server.attemptedAt : server.sampledAt
            let matches: Bool
            switch watch.condition {
            case .idle: matches = activity == .idle && server.snapshot?.gpuError == nil
            case .busy: matches = activity == .busy && server.snapshot?.gpuError == nil
            case .offline: matches = activity == .offline
            case .online: matches = activity != .offline && server.snapshot != nil
            }
            guard matches, let sample else {
                watch.matchedSince = nil
                watch.lastSample = nil
                watch.latched = false
                continue
            }
            // Gaps, clock changes and collector restarts break a continuous hold.
            let maxGap = max(activity == .offline ? 600 : 60, state.interval * 3)
            if let previous = watch.lastSample, sample < previous || sample.timeIntervalSince(previous) > maxGap {
                watch.matchedSince = nil
            }
            watch.lastSample = sample
            if watch.matchedSince == nil { watch.matchedSince = max(watch.createdAt, min(now, sample)) }
            guard !watch.latched, watch.holdSeconds == 0 || sample.timeIntervalSince(watch.matchedSince!) >= watch.holdSeconds else { continue }
            watch.latched = true
            if watch.once { watch.status = "triggered" }
            cursor += 1
            let event = Event(cursor: cursor, watchID: id, serverID: server.config.id, serverName: server.config.name,
                              condition: watch.condition, observedAt: sample,
                              message: "\(server.config.name): \(watch.condition.rawValue). Re-check current state before continuing; GPU idle does not prove job success.")
            events.append(event)
            emitted.append(event)
        }
        if events.count > 256 { events.removeFirst(events.count - 256) }
        return emitted
    }
}
#endif
