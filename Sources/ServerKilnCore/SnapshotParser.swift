import Foundation

/// Parses the output of `RemoteScript` into a `ServerSnapshot`.
public enum SnapshotParser {
    /// Process names that typically indicate a training / evaluation job.
    static let workloadKeywords = [
        "python", "torchrun", "deepspeed", "accelerate", "vllm", "sglang",
        "llamafactory", "swift", "megatron", "colossalai", "horovodrun", "mpirun", "jupyter",
    ]

    public static func parse(_ output: String, now: Date = Date()) -> ServerSnapshot {
        let sections = splitSections(output)
        var sys = SystemStat()

        sys.hostname = sections["HOST"]?.first?.trimmed ?? ""
        sys.os = sections["OS"]?.first?.trimmed ?? ""
        sys.uptimeSeconds = sections["UPTIME"]?.first.flatMap { Double($0.trimmed) }
        sys.cpuCores = sections["NCPU"]?.first.flatMap { Int($0.trimmed) }
        if let load = sections["LOAD"]?.first {
            sys.load = load.split(separator: " ").prefix(3).compactMap { Double($0) }
        }
        if let cpu = sections["CPU"] { sys.cpuUsage = parseCPU(cpu) }
        for line in sections["MEM"] ?? [] {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == ":" })
            guard parts.count >= 2, let v = Double(parts[1]) else { continue }
            if parts[0] == "MemTotal" { sys.memTotalKB = v }
            if parts[0] == "MemAvailable" { sys.memAvailableKB = v }
        }
        if let disk = sections["DISK"]?.first {
            let p = disk.split(separator: " ", omittingEmptySubsequences: true)
            if p.count >= 3 {
                sys.diskTotalKB = Double(p[1])
                sys.diskUsedKB = Double(p[2])
            }
        }

        // One line normally; two on a session's first request (start, end).
        // Per line: uptime, rx, tx, then rx / tx of LAN-only interfaces.
        let netSamples = (sections["NET"] ?? []).map { $0.split(separator: " ").compactMap { Double($0) } }.filter { $0.count >= 3 }
        func netStat(_ v: [Double]) -> SystemStat {
            var s = SystemStat()
            s.netSampleUptime = v[0]
            s.netRxBytes = v[1]
            s.netTxBytes = v[2]
            if v.count >= 5 {
                s.netLANIfRxBytes = v[3]
                s.netLANIfTxBytes = v[4]
            }
            return s
        }
        let net = parseNetSockets(sections["NETSOCK"] ?? [])
        if let last = netSamples.last {
            let s = netStat(last)
            sys.netSampleUptime = s.netSampleUptime
            sys.netRxBytes = s.netRxBytes
            sys.netTxBytes = s.netTxBytes
            sys.netLANIfRxBytes = s.netLANIfRxBytes
            sys.netLANIfTxBytes = s.netLANIfTxBytes
            sys.netLANSocketRxRate = net.lanRx
            sys.netLANSocketTxRate = net.lanTx
            if netSamples.count >= 2 { sys = sys.withRates(previous: netStat(netSamples[0])) }
        }

        let hasSMI = sections["GPU"] != nil
        var gpus: [GPUStat] = []
        var gpuError: String?
        for line in sections["GPU"] ?? [] where !line.trimmed.isEmpty {
            if let gpu = parseGPU(line) {
                gpus.append(gpu)
            } else if gpuError == nil {
                gpuError = line.trimmed
            }
        }

        var cwd: [Int: String] = [:]
        for line in sections["CWD"] ?? [] {
            let p = line.split(separator: " ", maxSplits: 1).map(String.init)
            if p.count == 2, let pid = Int(p[0]) { cwd[pid] = p[1] }
        }
        let ps = parsePS(sections["PS"] ?? [])
        var tasks: [GPUTask] = []
        var byPID: [Int: GPUTask] = [:]
        let indexByUUID = Dictionary(gpus.map { ($0.uuid, $0.index) }, uniquingKeysWith: { a, _ in a })
        for line in sections["APPS"] ?? [] {
            let f = line.split(separator: ",").map { String($0).trimmed }
            guard f.count >= 3, let pid = Int(f[1]) else { continue }
            let mem = Double(f[2])
            let gpuIdx = indexByUUID[f[0]]
            if var t = byPID[pid] {
                if let g = gpuIdx, !t.gpuIndices.contains(g) { t.gpuIndices.append(g) }
                t.memoryMiB = (t.memoryMiB ?? 0) + (mem ?? 0)
                byPID[pid] = t
            } else {
                let info = ps[pid]
                byPID[pid] = GPUTask(
                    pid: pid,
                    user: info?.user ?? "?",
                    elapsedSeconds: info?.elapsedSeconds,
                    command: info?.command ?? String(appLocalized: "(进程不可见)"),
                    gpuIndices: gpuIdx.map { [$0] } ?? [],
                    memoryMiB: mem,
                    cpuPercent: info?.cpuPercent,
                    rssKB: info?.rssKB,
                    cwd: cwd[pid]
                )
            }
        }
        tasks = byPID.values.sorted { ($0.gpuIndices.first ?? .max, $0.pid) < ($1.gpuIndices.first ?? .max, $1.pid) }

        // Containers often hide GPU processes from nvidia-smi (or report host
        // PIDs we can't see). Fall back to the top CPU consumers that look
        // like ML workloads, keeping the GPU memory nvidia-smi attributed.
        let invisible = !tasks.isEmpty && tasks.allSatisfy { $0.command == String(appLocalized: "(进程不可见)") }
        if tasks.isEmpty || invisible {
            let gpuMem = invisible ? tasks.compactMap(\.memoryMiB).reduce(0, +) : nil
            let gpuIdx = invisible ? Array(Set(tasks.flatMap(\.gpuIndices))).sorted() : []
            let top = parsePS(sections["TOP"] ?? []).values
            tasks = top
                .filter { isWorkload($0.command) && ($0.cpuPercent ?? 0) >= 1 }
                .sorted { ($0.cpuPercent ?? 0) > ($1.cpuPercent ?? 0) }
                .prefix(8)
                .map { t in
                    var t = t
                    t.cwd = cwd[t.pid]
                    return t
                }
            if invisible {
                if tasks.isEmpty {
                    // Nothing recognisable: keep the "invisible" GPU entries.
                    tasks = byPID.values.sorted { $0.pid < $1.pid }
                } else if let gpuMem {
                    // Attribute the GPUs to the busiest workload.
                    tasks[0].gpuIndices = gpuIdx
                    tasks[0].memoryMiB = gpuMem
                }
            }
        }

        // Top CPU and memory users, without our own collector / ssh noise.
        let candidates = parsePS((sections["TOP"] ?? []) + (sections["TOPMEM"] ?? []) + (sections["PS"] ?? []))
            .values.filter { !isCollectorNoise($0.command) }
        let byCPU = candidates.sorted { ($0.cpuPercent ?? 0, -$0.pid) > ($1.cpuPercent ?? 0, -$1.pid) }
        let byMem = candidates.sorted { ($0.rssKB ?? 0, -$0.pid) > ($1.rssKB ?? 0, -$1.pid) }
        // Busiest network users by total and by internet traffic. Owners
        // come from `@@NETPS`; groups without one get a descriptive label.
        let netPS = parsePS(sections["NETPS"] ?? [])
        var netByPID: [Int: NetUsage] = [:]
        var netTasks: [GPUTask] = []
        for usage in net.usage {
            if let pid = Int(usage.key) {
                netByPID[pid] = usage
                if let info = netPS[pid] ?? candidates.first(where: { $0.pid == pid }) {
                    netTasks.append(usage.apply(to: info))
                }
            } else if let group = usage.groupTask() {
                netTasks.append(group)
            }
        }
        let byNet = netTasks.sorted { ($0.netRates(includingLAN: true).map { $0.rx + $0.tx } ?? 0) > ($1.netRates(includingLAN: true).map { $0.rx + $0.tx } ?? 0) }
        let byPublic = netTasks.sorted { ($0.netRates(includingLAN: false).map { $0.rx + $0.tx } ?? 0) > ($1.netRates(includingLAN: false).map { $0.rx + $0.tx } ?? 0) }

        var seen: Set<Int> = []
        let processes = (byCPU.prefix(6) + byMem.prefix(6) + byNet.prefix(6) + byPublic.prefix(6))
            .filter { seen.insert($0.pid).inserted }
            .map { p -> GPUTask in
                var p = p
                if !p.isNetworkGroup {
                    p.cwd = cwd[p.pid]
                    if let usage = netByPID[p.pid] { p = usage.apply(to: p) }
                }
                return p
            }

        return ServerSnapshot(system: sys, hasNvidiaSMI: hasSMI, gpus: gpus, gpuError: gpus.isEmpty ? gpuError : nil, tasks: tasks,
                              fetchedAt: now, processes: processes)
    }

    // MARK: - Network

    /// One `P` line of `@@NETSOCK` plus its `R` peers; rates in bytes/second.
    struct NetUsage {
        var key: String
        var publicRx, publicTx, lanRx, lanTx: Double
        var user: String
        var peers: [NetPeer] = []

        func apply(to task: GPUTask) -> GPUTask {
            var t = task
            t.netPublicRxRate = publicRx
            t.netPublicTxRate = publicTx
            t.netLANRxRate = lanRx
            t.netLANTxRate = lanTx
            t.netPeers = peers
            return t
        }

        /// Traffic without a visible process: `k2049` (kernel NFS client),
        /// `snginx.service` (systemd unit), `u1000` (another user).
        func groupTask() -> GPUTask? {
            guard let kind = key.first else { return nil }
            let rest = String(key.dropFirst())
            let user = user == "-" ? "?" : user
            let command: String
            switch kind {
            case "k":
                let port = Int(rest) ?? 0
                command = switch port {
                case 2049, 20048, 111: "NFS"
                case 445, 139: "SMB"
                case 3260: "iSCSI"
                default: "kernel :\(port)"
                }
            case "s": command = rest.hasSuffix(".service") ? String(rest.dropLast(8)) : rest
            case "u": command = String(appLocalized: "\(user) 的进程")
            default: return nil
            }
            // Stable negative id per group (FNV-1a), clear of real pids.
            var hash: UInt32 = 2_166_136_261
            for b in key.utf8 { hash = (hash ^ UInt32(b)) &* 16_777_619 }
            let pid = -Int(hash & 0x3fff_ffff) - 1
            return apply(to: GPUTask(pid: pid, user: kind == "k" ? "kernel" : user, elapsedSeconds: nil, command: command))
        }
    }

    static func parseNetSockets(_ lines: [String]) -> (lanRx: Double?, lanTx: Double?, usage: [NetUsage]) {
        var lanRx: Double?, lanTx: Double?
        var usage: [NetUsage] = []
        var peers: [String: [NetPeer]] = [:]
        var names: [String: String] = [:]
        for line in lines {
            let f = line.split(separator: " ").map(String.init)
            switch f.first {
            case "T" where f.count >= 3:
                lanRx = Double(f[1])
                lanTx = Double(f[2])
            case "P" where f.count >= 8:
                guard let pr = Double(f[3]), let pt = Double(f[4]), let lr = Double(f[5]), let lt = Double(f[6]) else { continue }
                usage.append(NetUsage(key: f[1], publicRx: pr, publicTx: pt, lanRx: lr, lanTx: lt, user: f[7]))
            case "R" where f.count >= 8:
                guard let rx = Double(f[4]), let tx = Double(f[5]) else { continue }
                peers[f[1], default: []].append(NetPeer(ip: f[2], port: Int(f[3]), rxRate: rx, txRate: tx,
                                                        isLAN: f[6] == "1", inbound: f[7] == "i"))
            case "N" where f.count >= 3:
                names[f[1]] = f[2]
            default: continue
            }
        }
        for i in usage.indices {
            usage[i].peers = (peers[usage[i].key] ?? [])
                .map { p in
                    var p = p
                    p.host = names[p.ip]
                    return p
                }
                .sorted { $0.rxRate + $0.txRate > $1.rxRate + $1.txRate }
        }
        return (lanRx, lanTx, usage)
    }

    // MARK: - Helpers

    static func splitSections(_ output: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var current: String?
        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).replacingOccurrences(of: "\r", with: "")
            if line.hasPrefix("@@") {
                current = String(line.dropFirst(2)).trimmed
                result[current!, default: []] = result[current!] ?? []
            } else if let c = current, !line.isEmpty {
                result[c, default: []].append(line)
            }
        }
        return result
    }

    static func parseCPU(_ lines: [String]) -> Double? {
        func fields(_ s: String) -> [Double] {
            s.split(separator: " ").dropFirst().compactMap { Double($0) }
        }
        guard lines.count >= 2 else { return nil }
        let a = fields(lines[0]), b = fields(lines[1])
        guard a.count >= 4, b.count >= 4 else { return nil }
        // idle + iowait
        let idleA = a[3] + (a.count > 4 ? a[4] : 0)
        let idleB = b[3] + (b.count > 4 ? b[4] : 0)
        let totalA = a.prefix(8).reduce(0, +), totalB = b.prefix(8).reduce(0, +)
        let dt = totalB - totalA
        guard dt > 0 else { return nil }
        return min(1, max(0, 1 - (idleB - idleA) / dt))
    }

    static func parseGPU(_ line: String) -> GPUStat? {
        let f = line.split(separator: ",").map { String($0).trimmed }
        guard f.count >= 6, let idx = Int(f[0]) else { return nil }
        func num(_ i: Int) -> Double? { i < f.count ? Double(f[i]) : nil }
        var gpu = GPUStat(
            index: idx,
            uuid: f[1],
            name: f[2].replacingOccurrences(of: "NVIDIA ", with: ""),
            utilization: num(3) ?? 0,
            memoryUsedMiB: num(4) ?? 0,
            memoryTotalMiB: num(5) ?? 0,
            temperature: num(6),
            powerDraw: num(7),
            powerLimit: num(8)
        )
        // The driver can report the fault in a metric such as temperature while utilization is [N/A].
        if f.dropFirst(3).contains(where: { $0 == "[GPU requires reset]" || $0 == "GPU requires reset" }) {
            gpu.requiresReset = true
        } else if num(3) != nil || gpu.temperature != nil {
            gpu.requiresReset = false
        }
        return gpu
    }

    /// Parses `ps -o pid=,user=,etimes=,pcpu=,rss=,args=` output.
    static func parsePS(_ lines: [String]) -> [Int: GPUTask] {
        var out: [Int: GPUTask] = [:]
        for line in lines {
            let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 6, let pid = Int(parts[0]) else { continue }
            out[pid] = GPUTask(
                pid: pid,
                user: parts[1],
                elapsedSeconds: Int(parts[2]),
                command: parts[5],
                cpuPercent: Double(parts[3]),
                rssKB: Double(parts[4])
            )
        }
        return out
    }

    /// Monitoring, notebook and editor helpers that are Python (or run under
    /// it) but never the user's training job.
    /// Matched against the program and script names (basename of each
    /// argument), never against directories like `/root/miniconda3/…`.
    static let toolKeywords = [
        "nvitop", "gpustat", "nvtop", "nvidia-smi", "glances", "htop", "btop", "py-spy", "tensorboard",
        "jupyter", "ipykernel", "ipython", "kernelgateway", "debugpy", "pip", "pip3", "conda", "mamba",
        "wandb-service", "wandb_service", "supervisord", "multiprocessing.resource_tracker",
    ]

    /// Our own `ps`/collector shell and the ssh session carrying it.
    static func isCollectorNoise(_ command: String) -> Bool {
        let exe = command.split(separator: " ").first.map { String($0.split(separator: "/").last ?? "") } ?? ""
        return exe == "ps" || exe.hasPrefix("sshd") || command.contains("serverkiln/collect.sh")
            || command.hasPrefix("sh -c eval") || command.contains("base64 -d")
    }

    public static func isWorkload(_ command: String) -> Bool {
        let exe = command.split(separator: " ").first.map { String($0.split(separator: "/").last ?? "") }?.lowercased() ?? ""
        if exe.hasPrefix("ps") || exe.hasPrefix("sshd") { return false }
        guard workloadKeywords.contains(where: { exe.hasPrefix($0) }) else { return false }
        // `python …/bin/nvitop`, `python -m gpustat`, jupyter kernels, …
        let words = command.lowercased().split(separator: " ").prefix(6).map { word -> String in
            let base = String(word.split(separator: "/").last ?? word)
            return base.hasSuffix(".py") ? String(base.dropLast(3)) : base
        }
        return !words.dropFirst().contains { w in toolKeywords.contains { w == $0 || w.hasPrefix($0 + "-") || w.hasPrefix($0 + "_") } }
            && !command.contains("resource_tracker import")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
