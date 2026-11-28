import XCTest
@testable import ServerKilnCore

final class SSHConfigDiscoveryTests: XCTestCase {
    @MainActor
    func testDiscoversIncludedAliasesOnceAcrossLaunches() async throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: id)
        }
        let config = directory.appendingPathComponent("config")
        try "Include \(directory.path)/*.conf\nHost existing".write(to: config, atomically: true, encoding: .utf8)
        let first = SSHConfigDiscovery(defaults: defaults, configPath: config.path)
        await first.scan { _ in XCTFail("Existing hosts should stay available for manual import") }

        let included = directory.appendingPathComponent("cluster.conf")
        try "Host gpu1\tgpu2 gpu1 * !excluded -option github.com".write(to: included, atomically: true, encoding: .utf8)
        let next = SSHConfigDiscovery(defaults: defaults, configPath: config.path)
        var imported: [String] = []
        await next.scan { imported += $0 }
        XCTAssertEqual(imported, ["gpu1", "gpu2"])
        await next.scan { _ in XCTFail("Already discovered hosts should stay suppressed") }
    }

    @MainActor
    func testFirstConfigCreationAndReenable() async throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer {
            try? FileManager.default.removeItem(at: config)
            defaults.removePersistentDomain(forName: id)
        }
        let discovery = SSHConfigDiscovery(defaults: defaults, configPath: config.path)
        await discovery.scan { _ in XCTFail("No config yet") }
        try "Host first".write(to: config, atomically: true, encoding: .utf8)
        var imported: [String] = []
        await discovery.scan { imported += $0 }
        discovery.configure(enabled: false) { _ in XCTFail() }
        try "Host first added-while-off".write(to: config, atomically: true, encoding: .utf8)
        await discovery.scan { _ in XCTFail("Re-enabling should establish a fresh baseline") }

        try "Host first added-while-off added-after".write(to: config, atomically: true, encoding: .utf8)
        let detected = expectation(description: "Background discovery on startup")
        let updated = expectation(description: "Edit detected while the monitor is running")
        discovery.configure(enabled: true) { aliases in
            imported += aliases
            if aliases == ["added-after"] { detected.fulfill() }
            if aliases == ["live"] { updated.fulfill() }
        }
        defer { discovery.configure(enabled: false) { _ in XCTFail() } }
        await fulfillment(of: [detected], timeout: 3)
        try "Host first added-while-off added-after live".write(to: config, atomically: true, encoding: .utf8)
        await fulfillment(of: [updated], timeout: 15)
        XCTAssertEqual(imported, ["first", "added-after", "live"])
    }
}
