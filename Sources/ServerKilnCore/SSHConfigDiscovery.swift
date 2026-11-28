import Foundation

/// Tracks concrete SSH aliases independently of the monitor list so deleting a
/// server in the UI does not cause the next scan to import it again.
@MainActor
public final class SSHConfigDiscovery {
    private let defaults: UserDefaults
    private let configPath: String
    private let seenKey = "discoveredSSHHostAliases"
    private var task: Task<Void, Never>?

    public init(defaults: UserDefaults, configPath: String = SSHConfigParser.defaultPath) {
        self.defaults = defaults
        self.configPath = configPath
    }

    public func configure(enabled: Bool, onNewHosts: @escaping ([String]) -> Void) {
        guard enabled else {
            task?.cancel()
            task = nil
            defaults.removeObject(forKey: seenKey)
            return
        }
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await scan(onNewHosts: onNewHosts)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func scan(onNewHosts: ([String]) -> Void) async {
        guard let aliases = await Self.readAliases(path: configPath), !Task.isCancelled else { return }
        guard let stored = defaults.stringArray(forKey: seenKey) else {
            // First launch or re-enable: leave existing hosts for manual import.
            defaults.set(aliases, forKey: seenKey)
            return
        }
        let seen = Set(stored)
        let additions = aliases.filter { !seen.contains($0) }
        guard !additions.isEmpty else { return }
        onNewHosts(additions)
        defaults.set(stored + additions, forKey: seenKey)
    }

    private nonisolated static func readAliases(path: String) async -> [String]? {
        do {
            return try SSHConfigParser.read(path: path).map(\.alias)
        } catch CocoaError.fileReadNoSuchFile {
            // An absent config is a valid empty baseline before the first Host.
            return []
        } catch {
            return nil
        }
    }
}
