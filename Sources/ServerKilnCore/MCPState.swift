import Foundation

#if os(macOS)
import Darwin

/// Read-only handoff from the menu bar collector to agent-owned MCP processes.
/// Keep sample times separate from ServerSnapshot.fetchedAt (the UI freezes it).
public struct MCPState: Codable, Sendable {
    public struct Server: Codable, Sendable {
        public var config: ServerConfig
        public var activity: ServerActivity?
        public var snapshot: ServerSnapshot?
        public var error: String?
        public var sampledAt: Date?
        public var attemptedAt: Date?

        public init(config: ServerConfig, activity: ServerActivity?, snapshot: ServerSnapshot?, error: String?,
                    sampledAt: Date?, attemptedAt: Date?) {
            self.config = config
            self.activity = activity
            self.snapshot = snapshot
            self.error = error
            self.sampledAt = sampledAt
            self.attemptedAt = attemptedAt
        }

        public func isFresh(at now: Date, interval: TimeInterval) -> Bool {
            guard config.enabled, let date = activity == .offline ? attemptedAt : sampledAt else { return false }
            let age = now.timeIntervalSince(date)
            // Offline polling backs off to five minutes in Monitor.
            return age >= -5 && age <= max(activity == .offline ? 600 : 60, interval * 3)
        }
    }

    public var instanceID: UUID
    public var processID: Int32
    public var updatedAt: Date
    public var interval: TimeInterval
    public var servers: [Server]

    public init(instanceID: UUID, processID: Int32 = getpid(), updatedAt: Date = Date(),
                interval: TimeInterval, servers: [Server]) {
        self.instanceID = instanceID
        self.processID = processID
        self.updatedAt = updatedAt
        self.interval = interval
        self.servers = servers
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ServerKiln/mcp-state.json")
    }

    public func save(to url: URL = defaultURL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Create the temporary file privately before writing any snapshot/command data.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".mcp-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? fm.removeItem(at: temporary) }
        try handle.write(contentsOf: encoder.encode(self))
        try handle.close()
        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func load(from url: URL = defaultURL, at now: Date = Date()) throws -> MCPState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(Self.self, from: Data(contentsOf: url))
        guard state.processID > 0, kill(state.processID, 0) == 0,
              now.timeIntervalSince(state.updatedAt) >= -5,
              now.timeIntervalSince(state.updatedAt) <= max(600, state.interval * 3) else {
            throw MCPFailure("Mac collector is not running or its state is stale. Open ServerKiln.app.")
        }
        return state
    }
}

struct MCPFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
#endif
