import Foundation
import OSLog

/// Picks the live or mock client at startup, based on `health()`.
///
/// At launch it pings the live daemon a few times (with backoff) so a slow
/// cold-start doesn't fall through to the mock. If every attempt fails we
/// drop into `MockDaemonClient` so the app still has something to render —
/// HomeView surfaces a banner in that case so the user knows they're seeing
/// demo data, not their real workstreams. Either way we log the choice, and
/// the user can flip with Cmd-Shift-M (see `DispatchApp`).
@MainActor
final class DaemonResolver: ObservableObject {
    enum Mode: Equatable, Sendable {
        case live
        case mock
    }

    /// Why we ended up in the current mode. Used by HomeView to pick the
    /// right banner copy ("daemon offline" vs "explicit mock override" vs
    /// "you toggled it manually"). `unknown` only appears before `resolve()`
    /// runs; we seed `mode = .mock` so previews stay deterministic.
    enum ModeReason: Equatable, Sendable {
        /// Initial state, before `resolve()` has run.
        case unknown
        /// Live daemon answered `/health` with 2xx.
        case liveHealthy
        /// `/health` never answered after retries — assume the daemon is offline.
        case liveUnreachable
        /// `DISPATCH_DAEMON=mock` env var.
        case envOverride
        /// User picked it via the Cmd-Shift-M toggle.
        case userToggled
        /// `forcedMode:` constructor argument (SwiftUI previews / tests).
        case forced
    }

    @Published private(set) var mode: Mode = .mock
    @Published private(set) var modeReason: ModeReason = .unknown
    /// Initial client is the *empty* mock, not the demo-fixture mock. SwiftUI
    /// renders the view tree before `resolve()` finishes its `/health` probe
    /// (~3s cold-start window with retries), and any view bound to
    /// `resolver.client` will read this seed value during that race. Showing
    /// real-looking demo workstreams to a first-launch user — who can't tell
    /// fixtures from their own data — is the bug we're avoiding here. The
    /// demo fixtures are still reachable via the explicit Cmd-Shift-M toggle
    /// (`toggle()`) and via `forcedMode: .mock` (used by SwiftUI previews).
    @Published private(set) var client: DaemonClientProtocol = MockDaemonClient.empty()
    /// Bumped whenever `mode` changes; SwiftUI views can use this in
    /// `.task(id:)` to reload data when the underlying client swaps.
    @Published private(set) var modeToken: Int = 0

    private let liveBaseURL: URL
    private let logger = Logger(subsystem: "com.dispatch.app", category: "DaemonResolver")
    private let forcedMode: Mode?

    /// Number of `/health` probes before we give up and fall back to mock.
    /// 4 attempts × ~1.5s spacing covers a launchd cold start where the
    /// daemon's still warming up when the app's first probe fires.
    private let healthProbeAttempts: Int = 4
    private let healthProbeBackoff: Duration = .milliseconds(750)

    /// - Parameters:
    ///   - liveBaseURL: where the daemon lives. Defaults to `http://127.0.0.1:9876`.
    ///   - forcedMode: when set, skips probing and locks in this mode (used by
    ///     SwiftUI previews that want deterministic mock data).
    ///   - forcedClient: replaces the client `forcedMode` would pick, so tests
    ///     can watch what the views ask of it.
    init(liveBaseURL: URL = LiveDaemonClient.defaultBaseURL,
                forcedMode: Mode? = nil,
                forcedClient: DaemonClientProtocol? = nil) {
        self.liveBaseURL = liveBaseURL
        self.forcedMode = forcedMode
        if let forcedMode {
            self.mode = forcedMode
            self.modeReason = .forced
            self.client = forcedClient ?? ((forcedMode == .live)
                ? LiveDaemonClient(baseURL: liveBaseURL)
                : MockDaemonClient())
        }
    }

    /// Probes the daemon and chooses a client. Safe to call multiple times.
    func resolve() async {
        if let forcedMode {
            logger.info("DaemonResolver: forced mode = \(String(describing: forcedMode))")
            return
        }

        // Allow override via env var so devs can force mock mode without
        // having to take the daemon down.
        if let mode = Self.pickModeFromEnv(ProcessInfo.processInfo.environment), mode == .mock {
            logger.info("DaemonResolver: DISPATCH_DAEMON=mock — using mock client.")
            switchTo(.mock, reason: .envOverride, client: MockDaemonClient())
            return
        }

        let live = LiveDaemonClient(baseURL: liveBaseURL)
        let healthy = await probeHealthWithRetry(live)
        if healthy {
            logger.info("DaemonResolver: live daemon at \(self.liveBaseURL.absoluteString) is healthy — using LiveDaemonClient.")
            switchTo(.live, reason: .liveHealthy, client: live)
        } else {
            // Empty mock — not the demo fixtures. The first-launch UX is a
            // welcome screen with a Retry button, not five fake workstreams.
            logger.notice("DaemonResolver: no live daemon at \(self.liveBaseURL.absoluteString) after \(self.healthProbeAttempts) attempts — using empty client.")
            switchTo(.mock, reason: .liveUnreachable, client: MockDaemonClient.empty())
        }
    }

    /// Resolve a `DISPATCH_DAEMON` env override into a Mode. Returns nil
    /// when the var is unset or holds a value we don't recognize. Legacy
    /// `MANAGER_DAEMON` is no longer honored — v1.3 deletes the fallback.
    /// Pulled out as a static so it's testable without a full resolver;
    /// `nonisolated` so XCTest can call it off the main actor.
    nonisolated static func pickModeFromEnv(_ env: [String: String]) -> Mode? {
        guard let raw = env["DISPATCH_DAEMON"]?.lowercased() else { return nil }
        switch raw {
        case "mock": return .mock
        case "live": return .live
        default: return nil
        }
    }

    /// Re-probes the daemon and switches to live mode if it's reachable.
    /// If the probe fails, attempts to start the launchd-managed daemon
    /// (`com.dispatch.daemon`) and re-probes once. Used as a "Retry" /
    /// "Start daemon" affordance from the mock-mode banner.
    func retryConnection() async {
        if forcedMode != nil { return }
        let live = LiveDaemonClient(baseURL: liveBaseURL)
        if await probeHealthWithRetry(live) {
            logger.info("DaemonResolver: retryConnection succeeded — switching to live.")
            switchTo(.live, reason: .liveHealthy, client: live)
            return
        }
        logger.notice("DaemonResolver: probe failed — attempting to start launchd agent com.dispatch.daemon.")
        let started = await startLaunchdAgent()
        if started, await probeHealthWithRetry(live) {
            logger.info("DaemonResolver: launchd agent started, daemon healthy — switching to live.")
            switchTo(.live, reason: .liveHealthy, client: live)
            return
        }
        logger.notice("DaemonResolver: retryConnection failed — staying on mock.")
        modeToken &+= 1
    }

    /// Tries to bring the launchd-managed daemon up. Order:
    ///   1. `kickstart -k` — works whether the agent is loaded (kills +
    ///      restarts) or not (returns non-zero, which we ignore).
    ///   2. `bootstrap` — only succeeds when the agent isn't loaded; loads
    ///      the plist from `~/Library/LaunchAgents`.
    /// Returns true if either step exited 0. Sandbox must be disabled
    /// (entitlements: `com.apple.security.app-sandbox = false`) for
    /// `Process()` to spawn `/bin/launchctl`; v1.2 already disables it.
    private func startLaunchdAgent() async -> Bool {
        let label = "com.dispatch.daemon"
        let uid = getuid()
        let domain = "gui/\(uid)"
        let plist = FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
            .path

        if await runLaunchctl(["kickstart", "-k", "\(domain)/\(label)"]) {
            return true
        }
        if FileManager.default.fileExists(atPath: plist),
           await runLaunchctl(["bootstrap", domain, plist]) {
            return true
        }
        return false
    }

    private func runLaunchctl(_ args: [String]) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                p.arguments = args
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                do {
                    try p.run()
                    p.waitUntilExit()
                    cont.resume(returning: p.terminationStatus == 0)
                } catch {
                    cont.resume(returning: false)
                }
            }
        }
    }

    /// Manual flip — wired to the Cmd-Shift-M menu item.
    func toggle() async {
        switch mode {
        case .live:
            switchTo(.mock, reason: .userToggled, client: MockDaemonClient())
        case .mock:
            let live = LiveDaemonClient(baseURL: liveBaseURL)
            switchTo(.live, reason: .userToggled, client: live)
        }
    }

    /// Hammers `/health` up to `healthProbeAttempts` times with a short
    /// backoff between attempts. First-launch cold starts (the daemon's
    /// launchd job hasn't woken up yet) are the dominant failure mode for
    /// a single-shot probe; retrying buys us ~3 seconds of grace without
    /// making warm starts feel slow.
    private func probeHealthWithRetry(_ live: LiveDaemonClient) async -> Bool {
        for attempt in 1...healthProbeAttempts {
            if await live.health() { return true }
            if attempt < healthProbeAttempts {
                try? await Task.sleep(for: healthProbeBackoff)
            }
        }
        return false
    }

    private func switchTo(_ newMode: Mode,
                          reason: ModeReason,
                          client: DaemonClientProtocol) {
        self.mode = newMode
        self.modeReason = reason
        self.client = client
        self.modeToken &+= 1
    }
}
