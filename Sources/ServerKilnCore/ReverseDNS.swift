import Foundation

/// Names internet peers by reverse DNS, looked up on this device in the
/// background so polling never waits on DNS. A name appears from the refresh
/// after it resolves. LAN peers are named on the server instead (/etc/hosts,
/// NFS / SMB mounts): this device's resolver doesn't know that network.
public final class ReverseDNS: @unchecked Sendable {
    public static let shared = ReverseDNS()

    private let lock = NSLock()
    /// "" caches "no PTR record".
    private var names: [String: String] = [:]
    private var pending: Set<String> = []
    private let queue = DispatchQueue(label: "cn.littleor.serverkiln.rdns", attributes: .concurrent)
    private static let maxPending = 4
    private static let maxCached = 4096

    /// Fills `host` of internet peers from the cache and queues lookups for
    /// the rest.
    public func annotate(_ processes: inout [GPUTask]) {
        lock.lock()
        defer { lock.unlock() }
        var wanted: [String] = []
        for i in processes.indices {
            guard var peers = processes[i].netPeers else { continue }
            for j in peers.indices where peers[j].host == nil && !peers[j].isLAN {
                if let name = names[peers[j].ip] {
                    if !name.isEmpty { peers[j].host = name }
                } else {
                    wanted.append(peers[j].ip)
                }
            }
            processes[i].netPeers = peers
        }
        if names.count > Self.maxCached { names.removeAll() }
        for ip in wanted where pending.count < Self.maxPending && pending.insert(ip).inserted {
            queue.async { [self] in
                let name = Self.lookup(ip) ?? ""
                lock.lock()
                names[ip] = name
                pending.remove(ip)
                lock.unlock()
            }
        }
    }

    static func lookup(_ ip: String) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &info) == 0, let ai = info else { return nil }
        defer { freeaddrinfo(info) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0
        else { return nil }
        let name = String(cString: host)
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}
