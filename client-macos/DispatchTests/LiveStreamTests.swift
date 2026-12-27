import XCTest
import SwiftUI
@testable import DispatchApp

/// The app follows every workstream over one shared stream, so the number of
/// connections it holds does not grow with the number of workstreams.
@MainActor
final class LiveStreamTests: XCTestCase {

    /// Intent: 100 workstreams open at most two streams (list and ticker).
    func testHomeScreenOpensAtMostTwoStreamsFor100Workstreams() async throws {
        let client = CountingClient(workstreamCount: 100)
        let window = Self.show(DaemonResolver(forcedMode: .mock, forcedClient: client))
        defer { Self.close(window) }

        // The ticker has read every history once it is running.
        try await waitUntil { client.historyReads >= 100 && client.openStreams >= 2 }
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(client.openStreams, 2)
        XCTAssertEqual(client.streamsOpened, 2)

        // A new workstream restarts the ticker; it must end up following again.
        _ = try await client.createWorkstream(id: "added", title: "Added")
        client.send(Self.event("added-start", workstream: "added"))
        try await waitUntil { client.historyReads >= 201 }
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(client.openStreams, 2)
    }

    /// Intent: a list refresh still waiting when the client is swapped (as at
    /// launch, from the empty client to the service) never replaces the new list.
    func testSwappingTheClientDropsTheOldClientsPendingRefresh() async throws {
        let client = CountingClient(workstreamCount: 2)
        let resolver = DaemonResolver(forcedMode: .live, forcedClient: client)
        let window = Self.show(resolver)
        defer { Self.close(window) }
        try await waitUntil { client.listReads == 1 && client.openStreams == 2 }

        await resolver.toggle()
        // Longer than the list's one second debounce.
        try await Task.sleep(for: .seconds(2))

        XCTAssertEqual(client.listReads, 1)
    }

    /// Intent: the ticker's stream opens before it reads histories, so an event
    /// appended during that read is not missed.
    func testTickerKeepsAnEventAppendedWhileItReadsHistory() async throws {
        let client = CountingClient(workstreamCount: 2)
        let late = Self.event("late", workstream: "ws-0")
        client.onFirstHistoryRead = { client.send(late) }
        let ticker = LiveTickerViewModel()

        let following = Task { await ticker.follow(client: client, workstreams: client.all) }
        defer { following.cancel() }

        try await waitUntil { ticker.entries.contains { $0.id == "late" } }
    }

    /// Intent: a dropped stream reopens after a short delay.
    func testTickerReopensADroppedStreamAndReadsWhatItMissed() async throws {
        let client = CountingClient(workstreamCount: 2)
        let ticker = LiveTickerViewModel()
        let following = Task { await ticker.follow(client: client, workstreams: client.all) }
        defer { following.cancel() }
        try await waitUntil { client.openStreams == 1 && client.historyReads == 2 }

        client.history["ws-1"] = [Self.event("during-gap", workstream: "ws-1")]
        client.dropStreams()
        try await waitUntil { ticker.entries.contains { $0.id == "during-gap" } }

        client.send(Self.event("after-gap", workstream: "ws-0"))
        try await waitUntil { ticker.entries.contains { $0.id == "after-gap" } }
        XCTAssertEqual(client.openStreams, 1)

        following.cancel()
        try await waitUntil { client.openStreams == 0 }
    }

    private static func show(_ resolver: DaemonResolver) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ContentView()
                .environmentObject(resolver)
                .environmentObject(URLRouter())
        )
        window.orderFrontRegardless()
        return window
    }

    private static func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private static func event(_ id: String, workstream: String) -> Event {
        Event(
            ts: Date(), workstreamID: workstream, sessionID: "sess-abc",
            type: .toolUse, id: id,
            payload: .toolUse(.init(tool: "Bash", summary: "npm test"))
        )
    }

    private func waitUntil(_ condition: () -> Bool,
                           file: StaticString = #filePath,
                           line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now > deadline {
                XCTFail("condition not met within 10s", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Demo client that counts the streams opened on it and lets a test send on
/// them or drop them.
private final class CountingClient: MockDaemonClient, @unchecked Sendable {
    let all: [Workstream]
    var history: [String: [Event]] = [:]
    var onFirstHistoryRead: (() -> Void)?
    private(set) var historyReads = 0
    private(set) var listReads = 0
    private(set) var streamsOpened = 0
    private var open: [UUID: AsyncStream<Event>.Continuation] = [:]
    private let guardLock = NSRecursiveLock()

    var openStreams: Int { guardLock.withLock { open.count } }

    init(workstreamCount: Int) {
        all = (0..<workstreamCount).map {
            Workstream(id: "ws-\($0)", title: "Workstream \($0)", createdAt: Date(), status: .active)
        }
        super.init(workstreams: all, eventsByWorkstream: [:], simulatedLatency: .zero)
    }

    override func listWorkstreams() async throws -> [Workstream] {
        guardLock.withLock { listReads += 1 }
        return try await super.listWorkstreams()
    }

    override func getEvents(workstreamID: String) async throws -> [Event] {
        let (events, hook): ([Event], (() -> Void)?) = guardLock.withLock {
            historyReads += 1
            let hook = onFirstHistoryRead
            onFirstHistoryRead = nil
            return (history[workstreamID] ?? [], hook)
        }
        hook?()
        return events
    }

    override func openAllEvents() async -> AsyncStream<Event>? { newStream() }

    override func streamEvents(workstreamID: String) -> AsyncStream<Event> { newStream() }

    func send(_ event: Event) {
        guardLock.withLock { open.values.forEach { $0.yield(event) } }
    }

    func dropStreams() {
        let dropped = guardLock.withLock { Array(open.values) }
        dropped.forEach { $0.finish() }
    }

    private func newStream() -> AsyncStream<Event> {
        let id = UUID()
        return AsyncStream { continuation in
            guardLock.withLock {
                streamsOpened += 1
                open[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.guardLock.withLock { self.open[id] = nil }
            }
        }
    }
}
