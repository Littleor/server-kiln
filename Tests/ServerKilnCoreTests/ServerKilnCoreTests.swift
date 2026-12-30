import XCTest
@testable import ServerKilnCore

final class SnapshotParserTests: XCTestCase {
    let gpuOutput = """
    @@HOST
    gpu-node-1
    @@OS
    Ubuntu 22.04.4 LTS
    @@UPTIME
    356421.52
    @@NCPU
    64
    @@LOAD
    12.50 11.20 10.03 5/1234 99999
    @@CPU
    cpu  1000 0 1000 8000 0 0 0 0 0 0
    cpu  1600 0 1400 8800 200 0 0 0 0 0
    @@MEM
    MemTotal:       527952936 kB
    MemAvailable:   263976468 kB
    @@DISK
    /dev/nvme0n1p2  1921724676 960862338 863171876  53% /
    @@NET
    1000.5 2000000 500000
    @@GPU
    0, GPU-aaa, NVIDIA GeForce RTX 4090, 98, 22000, 24564, 71, 410.50, 450.00
    1, GPU-bbb, NVIDIA GeForce RTX 4090, 0, 3, 24564, 34, 20.12, 450.00
    @@APPS
    GPU-aaa, 4242, 21980
    @@PS
       4242 ming       7384 99.5 10485760 python train.py --config configs/llama.yaml
    @@TOP
       4242 ming       7384 99.5 10485760 python train.py --config configs/llama.yaml
    @@CWD
    4242 /home/ming/proj with space
    @@END
    """

    func testParsesSystem() {
        let s = SnapshotParser.parse(gpuOutput)
        XCTAssertEqual(s.system.hostname, "gpu-node-1")
        XCTAssertEqual(s.system.os, "Ubuntu 22.04.4 LTS")
        XCTAssertEqual(s.system.cpuCores, 64)
        XCTAssertEqual(s.system.load, [12.5, 11.2, 10.03])
        XCTAssertEqual(s.system.uptimeSeconds ?? 0, 356421.52, accuracy: 0.01)
        XCTAssertEqual(s.system.cpuUsage ?? 0, 0.5, accuracy: 0.001) // Δidle(+iowait)=1000 of Δtotal=2000
        XCTAssertEqual(s.system.memFraction ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(s.system.diskFraction ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(s.system.netRxBytes, 2_000_000)

        var next = s.system
        next.netSampleUptime = 1002.5
        next.netRxBytes = 2_000_000 + 2 * 1_048_576
        next.netTxBytes = 500_000 + 2048
        let r = next.withRates(previous: s.system)
        XCTAssertEqual(r.netRxRate ?? 0, 1_048_576, accuracy: 1)
        XCTAssertEqual(r.netTxRate ?? 0, 1024, accuracy: 1)
        XCTAssertEqual(Format.rate(r.netRxRate), "1.0M")
        XCTAssertEqual(Format.rate(r.netTxRate), "1K")

        // Counter reset keeps the previous rate instead of going negative.
        var reset = next
        reset.netSampleUptime = 1003.5
        reset.netRxBytes = 10
        XCTAssertEqual(reset.withRates(previous: r).netRxRate, r.netRxRate)
    }

    func testNetworkSplitAndProcessRates() {
        let out = """
        @@NCPU
        8
        @@NET
        100.0 1000000 2000000 400000 100000
        102.0 3000000 2400000 1400000 100000
        @@NETSOCK
        T 100000 50000
        P 4242 900000 600000 200000 100000 0 ming
        R 4242 1.2.3.4 443 500000 150000 0 o
        R 4242 10.0.0.9 873 100000 0 1 o
        R 4242 9.9.9.9 - 100000 50000 0 i
        P k2049 300000 0 0 250000 50000 root
        R k2049 192.168.232.161 2049 250000 50000 1 o
        N 192.168.232.161 nas.internal
        P snginx.service 200 100 100 0 0 www
        P u1001 100 50 50 0 0 bob
        P 999 10 10 0 0 0 root
        @@NOGPU
        @@TOP
           4242 ming       7384 99.5 10485760 python download.py
            100 root        500  1.0 2048 nginx
        @@NETPS
           4242 ming       7384 99.5 10485760 python download.py
        @@CWD
        4242 /data
        """
        let s = SnapshotParser.parse(out)
        // Totals over 2 s: rx 1 MB/s, tx 200 KB/s. LAN interface rx 500 KB/s
        // plus 100 KB/s of LAN connections on the internet-facing interface.
        XCTAssertEqual(s.system.netRxRate ?? 0, 1_000_000, accuracy: 1)
        XCTAssertEqual(s.system.netLANRxRate ?? 0, 600_000, accuracy: 1)
        XCTAssertEqual(s.system.netLANTxRate ?? 0, 50_000, accuracy: 1)
        XCTAssertEqual(s.system.netRates(includingLAN: false).rx ?? 0, 400_000, accuracy: 1)
        XCTAssertEqual(s.system.netRates(includingLAN: true).tx ?? 0, 200_000, accuracy: 1)
        XCTAssertTrue(s.system.hasProcessNetwork)

        let dl = s.processes.first { $0.pid == 4242 }
        XCTAssertEqual(dl?.netPublicRxRate, 600_000)
        XCTAssertEqual(dl?.netPeers?.map(\.address), ["1.2.3.4:443", "9.9.9.9", "10.0.0.9:873"])
        XCTAssertEqual(dl?.netPeers?.map(\.inbound), [false, true, false])
        XCTAssertEqual(dl?.shownPeers(includingLAN: false).map(\.ip), ["1.2.3.4", "9.9.9.9"])
        XCTAssertEqual(dl?.cwd, "/data")
        XCTAssertEqual(dl?.netRates(includingLAN: false)?.rx, 600_000)

        let nfs = s.processes.first { $0.isNetworkGroup && $0.user == "kernel" }
        XCTAssertEqual(nfs?.command, "NFS")
        XCTAssertEqual(nfs?.user, "kernel")
        XCTAssertEqual(nfs?.netPeers?.first?.name, "nas.internal")
        XCTAssertEqual(s.processes.first { $0.isNetworkGroup && $0.command == "nginx" }?.user, "www")
        XCTAssertEqual(s.processes.first { $0.user == "bob" }?.command, "bob 的进程")
        XCTAssertEqual(nfs?.netRates(includingLAN: false).map { $0.rx + $0.tx }, 0)
        XCTAssertEqual(nfs?.netRates(includingLAN: true)?.rx, 250_000)
        // Owner gone between `ss` and `ps`: dropped rather than shown blank.
        XCTAssertNil(s.processes.first { $0.pid == 999 })
        // CPU-only processes carry no network figures.
        XCTAssertNil(s.processes.first { $0.pid == 100 }?.netRates(includingLAN: true))
    }

    func testReverseDNSLookupUsesSystemResolver() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "needs network")
        XCTAssertEqual(ReverseDNS.lookup("8.8.8.8"), "dns.google")
        XCTAssertNil(ReverseDNS.lookup("not an ip"))
    }

    func testNetworkWithoutSocketStats() {
        // Older collectors and hosts without `ss`: totals only, no split.
        let s = SnapshotParser.parse("@@NET\n10 100 100\n12 300 500\n@@NOGPU\n")
        XCTAssertEqual(s.system.netRxRate ?? 0, 100, accuracy: 0.1)
        XCTAssertNil(s.system.netLANRxRate)
        XCTAssertFalse(s.system.hasProcessNetwork)
        XCTAssertEqual(s.system.netRates(includingLAN: false).tx ?? 0, 200, accuracy: 0.1)
    }

    func testParsesGPUsAndTasks() {
        let s = SnapshotParser.parse(gpuOutput)
        XCTAssertTrue(s.isGPUServer)
        XCTAssertEqual(s.gpus.count, 2)
        XCTAssertEqual(s.gpus[0].name, "GeForce RTX 4090")
        XCTAssertEqual(s.gpus[0].utilization, 98)
        XCTAssertEqual(s.gpus[0].powerDraw, 410.5)
        XCTAssertEqual(s.tasks.count, 1)
        XCTAssertEqual(s.tasks[0].pid, 4242)
        XCTAssertEqual(s.tasks[0].user, "ming")
        XCTAssertEqual(s.tasks[0].elapsedSeconds, 7384)
        XCTAssertEqual(s.tasks[0].gpuIndices, [0])
        XCTAssertEqual(s.tasks[0].command, "python train.py --config configs/llama.yaml")
        XCTAssertEqual(s.tasks[0].cpuPercent, 99.5)
        XCTAssertEqual(s.tasks[0].rssKB, 10_485_760)
        XCTAssertEqual(s.tasks[0].cwd, "/home/ming/proj with space")

        let policy = BusyPolicy()
        XCTAssertEqual(policy.busyCount(s), 1)
    }

    func testCPUOnlyServer() {
        let out = """
        @@HOST
        cpu-box
        @@NOGPU
        @@TOP
            1 root 100 0.0 1000 /sbin/init
          200 alice 50 250.0 204800 /usr/bin/python3 preprocess.py
        @@END
        """
        let s = SnapshotParser.parse(out)
        XCTAssertFalse(s.hasNvidiaSMI)
        XCTAssertFalse(s.isGPUServer)
        XCTAssertEqual(s.tasks.map(\.pid), [200])
    }

    func testNvidiaSMIErrorAndNAValues() {
        let out = """
        @@HOST
        broken
        @@GPU
        NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver.
        @@APPS
        @@PS
        @@END
        """
        let s = SnapshotParser.parse(out)
        XCTAssertTrue(s.hasNvidiaSMI)
        XCTAssertTrue(s.gpus.isEmpty)
        XCTAssertNotNil(s.gpuError)

        let na = SnapshotParser.parseGPU("0, GPU-x, NVIDIA A100-SXM4-80GB, 0, 1, 81920, 30, [N/A], [N/A]")
        XCTAssertEqual(na?.name, "A100-SXM4-80GB")
        XCTAssertNil(na?.powerDraw)
    }

    func testResetRequiredIsNeitherIdleNorBusy() throws {
        var snap = SnapshotParser.parse("""
        @@GPU
        0, GPU-a, NVIDIA A100, [N/A], 1, 81920, [GPU requires reset], [N/A], [N/A]
        1, GPU-b, NVIDIA A100, 0, 0, 81920, 35, [N/A], [N/A]
        """)
        let policy = BusyPolicy()
        let decoded = try JSONDecoder().decode(ServerSnapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(decoded.gpus[0].requiresReset, true)
        XCTAssertEqual(decoded.gpus[0].memoryTotalMiB, 81920)
        XCTAssertEqual(decoded.gpus[1].requiresReset, false)
        XCTAssertNil(decoded.gpuError)
        XCTAssertEqual(policy.activity(decoded), .degraded)
        snap.gpus[0].memoryUsedMiB = 4096
        XCTAssertEqual(policy.busyCount(snap), 0)
        snap.gpus[1].utilization = 74
        XCTAssertEqual(policy.busyCount(snap), 1)
        XCTAssertEqual(policy.activity(snap), .busy)
        let points = HistoryPoint.points(from: snap, at: Date())
        XCTAssertEqual(points[0].utilization, 74)
        XCTAssertNil(points[1].utilization)
    }

    func testContainerFallbackWhenAppsHidden() {
        let out = """
        @@HOST
        container
        @@GPU
        0, GPU-a, NVIDIA GeForce RTX 5090, 100, 30000, 32607, 70, 500, 575
        @@APPS
        @@PS
        @@TOP
          321 root 4000 101.0 4096000 /root/miniconda3/bin/python -m torch.distributed.run train.py
          99 root 5000 2.0 8000 sshd: root@notty
        @@END
        """
        let s = SnapshotParser.parse(out)
        XCTAssertEqual(s.tasks.map(\.pid), [321])
        XCTAssertEqual(s.tasks[0].gpuIndices, [])
    }

    func testMultiGPUProcessMerged() {
        let out = """
        @@GPU
        0, GPU-a, A100, 90, 40000, 81920, 60, 300, 400
        1, GPU-b, A100, 90, 40000, 81920, 60, 300, 400
        @@APPS
        GPU-a, 10, 39000
        GPU-b, 10, 39000
        @@PS
           10 bob 60 180.0 2048000 torchrun --nproc 2 train.py
        @@END
        """
        let s = SnapshotParser.parse(out)
        XCTAssertEqual(s.tasks.count, 1)
        XCTAssertEqual(s.tasks[0].gpuIndices, [0, 1])
        XCTAssertEqual(s.tasks[0].memoryMiB, 78000)
    }
}

final class SSHConfigParserTests: XCTestCase {
    func testParse() {
        let text = """
        # comment
        Host 8x4090.local
          HostName 8x4090.local
          User ming
          Port 12346

        Host a b
          HostName shared.example.com
        Host *
          User nobody
        Host github.com
          User git
        Host=eq
          HostName=1.2.3.4
        """
        let hosts = SSHConfigParser.parse(text)
        XCTAssertEqual(hosts.map(\.alias), ["8x4090.local", "a", "b", "eq"])
        XCTAssertEqual(hosts[0].port, 12346)
        XCTAssertEqual(hosts[0].summary, "ming@8x4090.local:12346")
        XCTAssertEqual(hosts[2].hostName, "shared.example.com")
        XCTAssertEqual(hosts[3].hostName, "1.2.3.4")
    }
}

final class GPUResetTrackerTests: XCTestCase {
    private let server = ServerConfig(name: "lab", target: "lab.example.com")
    private let fault = "[N/A], 1, 81920, [GPU requires reset]"
    private let healthy = "0, 1, 81920, 32"

    private func sample(_ rows: String...) -> ServerSnapshot {
        SnapshotParser.parse("@@GPU\n" + rows.joined(separator: "\n"))
    }

    func testStartupBatchesOnceAndTracksUUIDsWhileBusy() {
        var tracker = GPUResetTracker()
        let first = sample("3, GPU-a, A100, \(fault)", "0, GPU-b, A100, \(fault)", "2, GPU-c, A100, 80, 4000, 81920, 50")
        XCTAssertEqual(tracker.observe(server, first)?.failed, [0, 3])
        XCTAssertNil(tracker.observe(server, first))
        let reordered = sample("0, GPU-a, A100, \(fault)", "3, GPU-b, A100, \(fault)", "2, GPU-c, A100, 80, 4000, 81920, 50")
        XCTAssertNil(tracker.observe(server, reordered))
        let next = sample("0, GPU-a, A100, \(healthy)", "3, GPU-b, A100, \(fault)", "2, GPU-c, A100, 80, 4000, 81920, 50",
                          "1, GPU-d, A100, \(fault)")
        let change = tracker.observe(server, next)
        XCTAssertEqual(change?.recovered, [0])
        XCTAssertEqual(change?.failed, [1])
        XCTAssertNil(tracker.observe(server, next))
    }

    func testRecoveryNeedsSameCardAndReadableMetrics() {
        var tracker = GPUResetTracker()
        let normal = sample("0, GPU-a, A100, \(healthy)")
        let broken = sample("0, GPU-a, A100, \(fault)")
        XCTAssertNil(tracker.observe(server, normal))
        XCTAssertEqual(tracker.observe(server, broken)?.failed, [0])
        XCTAssertNil(tracker.observe(server, sample("nvidia-smi failed")))
        XCTAssertNil(tracker.observe(server, sample("0, GPU-b, A100, \(healthy)")))
        XCTAssertNil(tracker.observe(server, sample("0, GPU-a, A100, [N/A], 1, 81920, [N/A]")))
        XCTAssertNil(tracker.observe(server, broken))
        XCTAssertEqual(tracker.observe(server, normal)?.recovered, [0])
        XCTAssertNil(tracker.observe(server, normal))
        XCTAssertEqual(tracker.observe(server, broken)?.failed, [0])
    }

    func testMuteAndDisabledAlertsDoNotReplayAcrossServers() {
        var tracker = GPUResetTracker()
        let broken = sample("0, GPU-a, A100, \(fault)")
        var muted = server
        muted.muted = true
        XCTAssertNil(tracker.observe(muted, broken))
        XCTAssertNil(tracker.observe(server, broken))
        let other = ServerConfig(name: "other", target: "other.example.com")
        XCTAssertEqual(tracker.observe(other, broken)?.failed, [0])
        XCTAssertNil(tracker.observe(other, sample("0, GPU-a, A100, \(healthy)"), notify: false))
        XCTAssertNil(tracker.observe(other, sample("0, GPU-a, A100, \(healthy)")))
        tracker.forget(server.id)
        XCTAssertEqual(tracker.observe(server, broken)?.failed, [0])
    }
}

final class TransitionTrackerTests: XCTestCase {
    func testDebounce() {
        var t = TransitionTracker(requiredStreak: 2)
        let id = UUID()
        XCTAssertNil(t.observe(id, .busy))
        XCTAssertNil(t.observe(id, .idle))
        XCTAssertNil(t.observe(id, .busy)) // blip resets
        XCTAssertNil(t.observe(id, .idle))
        XCTAssertEqual(t.observe(id, .idle), ActivityTransition(serverID: id, from: .busy, to: .idle))
        XCTAssertNil(t.observe(id, .idle))
    }
}

final class FormatTests: XCTestCase {
    func testDuration() {
        XCTAssertEqual(Format.duration(30), "30s")
        XCTAssertEqual(Format.duration(3600 * 5 + 60 * 12), "5h 12m")
        XCTAssertEqual(Format.duration(86400 * 3 + 3600 * 4), "3d 4h")
        XCTAssertEqual(Format.mib(22000), "21.5G")
    }
}

final class HistoryStoreTests: XCTestCase {
    func testResetDoesNotRecordZeroUtilization() async {
        let store = HistoryStore(path: ":memory:")
        let id = UUID()
        let snap = SnapshotParser.parse("""
        @@GPU
        0, GPU-a, NVIDIA A100, [N/A], 1, 81920, [GPU requires reset], [N/A], [N/A]
        """)
        await store.record(server: id, snapshot: snap)
        for perGPU in [false, true] {
            let points = await store.query(server: id, since: .distantPast, bucket: 60, perGPU: perGPU)
            XCTAssertEqual(points.count, 1)
            XCTAssertNil(points.first?.utilization)
            XCTAssertEqual(points.first?.memoryUsedMiB, 1)
        }
    }

    func testRecordQueryAndPrune() async {
        let path = NSTemporaryDirectory() + "serverkiln-test-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = HistoryStore(path: path, minimumInterval: 60, retentionDays: 30)
        let id = UUID()
        var sys = SystemStat()
        sys.cpuUsage = 0.5
        func snap(_ u: Double) -> ServerSnapshot {
            ServerSnapshot(system: sys, hasNvidiaSMI: true, gpus: [
                GPUStat(index: 0, uuid: "a", name: "x", utilization: u, memoryUsedMiB: 50, memoryTotalMiB: 100),
                GPUStat(index: 1, uuid: "b", name: "x", utilization: 0, memoryUsedMiB: 0, memoryTotalMiB: 100),
            ], tasks: [])
        }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        await store.record(server: id, snapshot: snap(100), at: t0)
        await store.record(server: id, snapshot: snap(0), at: t0.addingTimeInterval(10)) // throttled
        await store.record(server: id, snapshot: snap(60), at: t0.addingTimeInterval(120))

        let agg = await store.query(server: id, since: t0.addingTimeInterval(-1), bucket: 60, perGPU: false)
        XCTAssertEqual(agg.count, 2)
        XCTAssertEqual(agg[0].utilization, 50) // mean of 100 and 0
        XCTAssertEqual(agg[0].memoryFraction ?? 0, 0.25, accuracy: 1e-9)
        XCTAssertEqual(agg[0].cpu, 0.5)

        let per = await store.query(server: id, since: t0.addingTimeInterval(-1), bucket: 3600, perGPU: true)
        XCTAssertEqual(per.map(\.gpu), [0, 1])
        XCTAssertEqual(per[0].utilization, 80)

        await store.prune(now: t0.addingTimeInterval(31 * 86400))
        let after = await store.query(server: id, since: .distantPast, bucket: 60, perGPU: false)
        XCTAssertTrue(after.isEmpty)
    }
}

final class RemoteScriptTests: XCTestCase {
    /// The loop script must be valid POSIX sh and answer one snapshot per line.
    func testLoopScriptRunsLocallyUnderSh() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", RemoteScript.loop]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        inPipe.fileHandleForWriting.write(Data("\n\n".utf8))
        try inPipe.fileHandleForWriting.close()
        p.waitUntilExit()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(out.components(separatedBy: "@@END").count - 1, 2)
        XCTAssertTrue(out.contains("@@HOST"))
    }

    func testMonitoringToolsAreNotWorkloads() {
        XCTAssertTrue(SnapshotParser.isWorkload("/opt/conda/bin/python -u train.py --lr 1e-4"))
        XCTAssertTrue(SnapshotParser.isWorkload("torchrun --nproc_per_node 8 train.py"))
        XCTAssertFalse(SnapshotParser.isWorkload("/usr/bin/python3 /usr/local/bin/nvitop"))
        XCTAssertFalse(SnapshotParser.isWorkload("python -m gpustat -i 1"))
        XCTAssertFalse(SnapshotParser.isWorkload("/env/bin/python /env/bin/jupyter-lab --port 8888"))
        XCTAssertFalse(SnapshotParser.isWorkload("python -c from multiprocessing.resource_tracker import main;main(5)"))
        XCTAssertFalse(SnapshotParser.isWorkload("/usr/bin/python3 -m ipykernel_launcher -f kernel.json"))
    }

    func testHostPIDsFallBackToVisibleWorkload() {
        let out = """
        @@HOST
        c
        @@GPU
        0, GPU-a, NVIDIA A100, 5, 65361, 81920, 40, 90, 400
        @@APPS
        GPU-a, 439282, 65354
        @@PS

        @@TOP
         563766 ma-user 3000 203.0 5344876 /env/bin/python train.py --cfg a.yaml
              1 ma-user 9000 1.0 50776 /home/ma-user/modelarts/ma-training-toolkit bootstrap run
        @@END
        """
        let s = SnapshotParser.parse(out)
        XCTAssertEqual(s.tasks.map(\.pid), [563766])
        XCTAssertEqual(s.tasks.first?.gpuIndices, [0])
        XCTAssertEqual(s.tasks.first?.memoryMiB, 65354)
    }
}
