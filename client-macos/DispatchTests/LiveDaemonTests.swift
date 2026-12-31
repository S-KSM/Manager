import XCTest
@testable import DispatchApp

/// The app's real requests against the daemon built into it. The mock client
/// accepts anything, so only this notices when the two disagree.
@MainActor
final class LiveDaemonTests: XCTestCase {

    /// Intent: creating a workstream in the app succeeds against the running
    /// daemon, which answered 400 while the app sent `workstream_id` for `id`.
    func testDaemonAcceptsTheAppsCreateWorkstreamRequest() async throws {
        let daemon = try await BundledDaemon.start()
        defer { daemon.stop() }

        let created = try await daemon.client.createWorkstream(
            id: "billing-migration",
            title: "Billing migration to Stripe"
        )
        XCTAssertEqual(created.id, "billing-migration")
        XCTAssertEqual(created.title, "Billing migration to Stripe")
        XCTAssertEqual(created.status, .active)

        let listed = try await daemon.client.listWorkstreams()
        XCTAssertEqual(listed.map(\.id), ["billing-migration"])
        XCTAssertEqual(listed.map(\.title), ["Billing migration to Stripe"])
    }
}

/// The app bundle's own daemon and Node, run on a free port with a throwaway
/// home folder, so an installed daemon and its data are left alone.
@MainActor
private struct BundledDaemon {
    let client: LiveDaemonClient
    private let process: Process
    private let log: Pipe
    private let home: URL

    struct StartFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func start() async throws -> BundledDaemon {
        let node = try XCTUnwrap(LaunchdInstaller.bundledNodeURL)
        let script = try XCTUnwrap(LaunchdInstaller.bundledDaemonURL)
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let port = try freePort()

        let process = Process()
        let log = Pipe()
        process.executableURL = node
        process.arguments = [script.path, "start"]
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin",
            "DISPATCH_HOME": home.path,
            "DISPATCH_PORT": String(port),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = log
        let daemon = BundledDaemon(
            client: LiveDaemonClient(
                baseURL: URL(string: "http://127.0.0.1:\(port)")!,
                tokenURL: home.appendingPathComponent("token")
            ),
            process: process, log: log, home: home
        )
        do {
            try process.run()
            try await daemon.waitUntilListening()
        } catch {
            daemon.stop()
            throw error
        }
        return daemon
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: home)
    }

    /// Reads the daemon's log until it says it is listening. The log ends when
    /// the daemon exits, so a failed start throws with what the daemon wrote.
    private func waitUntilListening() async throws {
        let hung = Task {
            try await Task.sleep(for: .seconds(20))
            process.terminate()
        }
        defer { hung.cancel() }
        var output = ""
        for try await line in log.fileHandleForReading.bytes.lines {
            if line.contains("listening on") { return }
            output += line + "\n"
        }
        throw StartFailure(description: "the bundled daemon stopped before listening:\n\(output)")
    }

    /// `DISPATCH_PORT` refuses 0, so ask the system for a port and hand it on.
    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else {
            throw StartFailure(description: "no free port: \(String(cString: strerror(errno)))")
        }
        return UInt16(bigEndian: address.sin_port)
    }
}
