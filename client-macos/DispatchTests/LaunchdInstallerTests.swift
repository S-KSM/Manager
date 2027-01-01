import XCTest
@testable import DispatchApp

@MainActor
final class LaunchdInstallerTests: XCTestCase {

    /// Intent: running the tests leaves the installed service and its launch
    /// agent alone. The tests run inside the app, which installs both when it
    /// opens. The second call shows only the tests stopped the first one.
    func testInstallsNothingWhileTheAppHostsTheTests() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plist = folder.appendingPathComponent("com.dispatch.daemon.plist")
        var calls: [[String]] = []
        let launchctl: LaunchdInstaller.Launchctl = { args in
            calls.append(args)
            return true
        }

        await LaunchdInstaller.ensureInstalled(plistURL: plist, launchctl: launchctl)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path))
        XCTAssertEqual(calls, [])

        await LaunchdInstaller.ensureInstalled(
            hostingTests: false, plistURL: plist, launchctl: launchctl
        )
        let installed = try String(contentsOf: plist, encoding: .utf8)
        XCTAssertTrue(installed.contains("\(Bundle.main.bundlePath)/Contents/Resources/daemon/bundle.cjs"))
        XCTAssertEqual(calls, [
            ["bootout", "gui/\(getuid())/com.dispatch.daemon"],
            ["bootstrap", "gui/\(getuid())", plist.path],
        ])
    }
}
