import Foundation

private extension String {
    /// `nil` when the string is empty, otherwise `self`. Convenience for
    /// optional-coalescing chains that prefer "no value" over "empty value".
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// In-process implementation of `DaemonClientProtocol` backed by `MockData`.
///
/// Used by:
///  - SwiftUI previews,
///  - the app at launch when the live daemon is unreachable,
///  - unit tests that don't want to spin up a daemon.
class MockDaemonClient: DaemonClientProtocol, @unchecked Sendable {
    private let eventsByWorkstream: [String: [Event]]
    private let memoryByWorkstream: [String: String]
    private let simulatedLatency: Duration

    /// Mutable state. Guarded by `lock` so concurrent UI taps stay safe.
    private var _workstreams: [Workstream]
    private var _interventions: [Intervention] = []
    private var _proposedSkills: [SkillProposal]
    private var _handbook: String
    private var _reports: [Report]
    private var _schedulerJobs: [SchedulerJob]
    private let _reportPresets: [ReportPreset]
    /// v1.4.20 — `nil` models an observation-only daemon (404 on
    /// `/orchestrator/state`).
    private var _orchestratorState: OrchestratorState?
    /// v1.4.20 — when set, `promoteSkill` reports a `teamBrainPath` the way
    /// the live daemon does with `DISPATCH_TEAM_BRAIN_DIR`.
    private let teamBrainDir: String?
    private let lock = NSLock()

    init(
        workstreams: [Workstream] = MockData.workstreams,
        eventsByWorkstream: [String: [Event]] = MockData.eventsByWorkstream,
        memoryByWorkstream: [String: String] = MockData.memoryByWorkstream,
        proposedSkills: [SkillProposal] = MockData.proposedSkills,
        handbook: String = MockData.handbook,
        reports: [Report] = MockData.reports,
        schedulerJobs: [SchedulerJob] = MockData.schedulerJobs,
        reportPresets: [ReportPreset] = MockData.reportPresets,
        links: [String: WorkstreamLink] = MockData.links,
        orchestratorState: OrchestratorState? = MockData.orchestratorState,
        teamBrainDir: String? = MockData.teamBrainDir,
        simulatedLatency: Duration = .milliseconds(50)
    ) {
        self._workstreams = workstreams
        self.eventsByWorkstream = eventsByWorkstream
        self.memoryByWorkstream = memoryByWorkstream
        self._proposedSkills = proposedSkills
        self._handbook = handbook
        self._reports = reports
        self._schedulerJobs = schedulerJobs
        self._reportPresets = reportPresets
        self._links = links
        self._orchestratorState = orchestratorState
        self.teamBrainDir = teamBrainDir
        self.simulatedLatency = simulatedLatency
    }

    // MARK: - v1.4.20: orchestrator

    func getOrchestratorState() async throws -> OrchestratorState? {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _orchestratorState
    }

    /// Test-only: swap the orchestrator snapshot (e.g. to simulate a run
    /// starting/ending, or the daemon dropping to observation-only).
    func setOrchestratorState(_ state: OrchestratorState?) {
        lock.lock()
        defer { lock.unlock() }
        _orchestratorState = state
    }

    func listLinks() async throws -> [WorkstreamLink] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return Array(_links.values).sorted { $0.workstreamID < $1.workstreamID }
    }

    /// Empty-state factory: mock with no workstreams / events / fixtures.
    /// Used by `DaemonResolver` when the live daemon is unreachable, so the
    /// UI reads "no data yet" instead of the demo cards. Distinct from the
    /// default initializer (which seeds the demo fixtures used for previews
    /// and the explicit Cmd-Shift-M toggle).
    static func empty() -> MockDaemonClient {
        MockDaemonClient(
            workstreams: [],
            eventsByWorkstream: [:],
            memoryByWorkstream: [:],
            proposedSkills: [],
            handbook: "",
            reports: [],
            schedulerJobs: [],
            reportPresets: MockData.reportPresets,
            links: [:],
            orchestratorState: nil,
            teamBrainDir: nil
        )
    }

    /// Read-only snapshot of every intervention this mock has accepted, in
    /// insertion order. Test-only helper; not part of the protocol.
    var interventions: [Intervention] {
        lock.lock()
        defer { lock.unlock() }
        return _interventions
    }

    /// Read-only snapshot of the current handbook contents (mock only).
    var handbookSnapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return _handbook
    }

    func health() async -> Bool { true }

    func listWorkstreams() async throws -> [Workstream] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _workstreams
    }

    func getWorkstream(id: String) async throws -> Workstream {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        let ws = _workstreams.first(where: { $0.id == id })
        lock.unlock()
        guard let ws else {
            throw DaemonError.badResponse(404)
        }
        return ws
    }

    func getMemory(workstreamID: String) async throws -> String {
        try? await Task.sleep(for: simulatedLatency)
        return memoryByWorkstream[workstreamID]
            ?? "# Workstream: \(workstreamID)\n\n_(no memory yet)_\n"
    }

    func getEvents(workstreamID: String) async throws -> [Event] {
        try? await Task.sleep(for: simulatedLatency)
        return eventsByWorkstream[workstreamID] ?? []
    }

    /// Always succeeds. Appends a synthetic `Intervention` (with a generated
    /// `id` and `created_at = now`, `delivered_at = nil`) into the in-memory
    /// store and returns it so the UI can roundtrip exactly like the live
    /// daemon does.
    func postIntervention(workstreamID: String,
                          kind: InterventionKind,
                          message: String,
                          rollbackToDecisionID: String?) async throws -> Intervention {
        try? await Task.sleep(for: simulatedLatency)
        let intervention = Intervention(
            id: "int_mock_\(UUID().uuidString.prefix(8))",
            workstreamID: workstreamID,
            kind: kind,
            payload: InterventionPayload(
                message: message.isEmpty ? nil : message,
                rollbackToDecisionID: rollbackToDecisionID
            ),
            createdAt: Date(),
            deliveredAt: nil
        )
        lock.lock()
        _interventions.append(intervention)
        lock.unlock()
        return intervention
    }

    func listPendingInterventions(workstreamID: String) async throws -> [Intervention] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _interventions.filter {
            $0.workstreamID == workstreamID && $0.deliveredAt == nil
        }
    }

    func decideApproval(workstreamID: String,
                        interventionID: String,
                        approved: Bool) async throws -> Intervention {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _interventions.firstIndex(where: { $0.id == interventionID }),
              _interventions[idx].kind == .approvalRequired,
              _interventions[idx].deliveredAt == nil
        else {
            throw DaemonError.transport(NSError(domain: "MockDaemon", code: 404))
        }
        let prior = _interventions[idx]
        let updated = Intervention(
            id: prior.id,
            workstreamID: prior.workstreamID,
            kind: prior.kind,
            payload: InterventionPayload(
                message: prior.payload.message,
                rollbackToDecisionID: prior.payload.rollbackToDecisionID,
                approvalRequest: prior.payload.approvalRequest,
                approvalDecision: ApprovalDecision(approved: approved)
            ),
            createdAt: prior.createdAt,
            deliveredAt: Date()
        )
        _interventions[idx] = updated
        return updated
    }

    func answerQuestion(workstreamID: String,
                        interventionID: String,
                        choice: String?,
                        freetext: String?) async throws -> Intervention {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _interventions.firstIndex(where: { $0.id == interventionID }),
              _interventions[idx].kind == .questionRequired,
              _interventions[idx].deliveredAt == nil
        else {
            throw DaemonError.transport(NSError(domain: "MockDaemon", code: 404))
        }
        let prior = _interventions[idx]
        let updated = Intervention(
            id: prior.id,
            workstreamID: prior.workstreamID,
            kind: prior.kind,
            payload: InterventionPayload(
                message: prior.payload.message,
                rollbackToDecisionID: prior.payload.rollbackToDecisionID,
                approvalRequest: prior.payload.approvalRequest,
                approvalDecision: prior.payload.approvalDecision,
                questionRequest: prior.payload.questionRequest,
                questionAnswer: QuestionAnswer(choice: choice, freetext: freetext)
            ),
            createdAt: prior.createdAt,
            deliveredAt: Date()
        )
        _interventions[idx] = updated
        return updated
    }

    // MARK: - v1: lifecycle

    func createWorkstream(id: String, title: String) async throws -> Workstream {
        try? await Task.sleep(for: simulatedLatency)
        let ws = Workstream(
            id: id,
            title: title,
            createdAt: Date(),
            status: .active,
            sessions: [],
            currentSubgoal: nil,
            latestConfidence: nil,
            needsAttention: false,
            todos: nil,
            latestActivity: nil,
            lastEventAt: nil,
            liveSession: false
        )
        lock.lock()
        // If a workstream with this id already exists, replace it. Otherwise
        // append. Mirrors the daemon's "create or no-op" semantics.
        if let idx = _workstreams.firstIndex(where: { $0.id == id }) {
            _workstreams[idx] = ws
        } else {
            _workstreams.append(ws)
        }
        lock.unlock()
        return ws
    }

    func updateWorkstream(id: String,
                          status: Workstream.Status?,
                          title: String?) async throws -> Workstream {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _workstreams.firstIndex(where: { $0.id == id }) else {
            throw DaemonError.badResponse(404)
        }
        let old = _workstreams[idx]
        let updated = Workstream(
            id: old.id,
            title: title ?? old.title,
            createdAt: old.createdAt,
            status: status ?? old.status,
            memoryPath: old.memoryPath,
            sessions: old.sessions,
            currentSubgoal: old.currentSubgoal,
            latestConfidence: old.latestConfidence,
            needsAttention: old.needsAttention,
            todos: old.todos,
            latestActivity: old.latestActivity,
            lastEventAt: old.lastEventAt,
            liveSession: old.liveSession
        )
        _workstreams[idx] = updated
        return updated
    }

    // MARK: - v1: digest

    func getDigest(since: Date?) async throws -> Digest {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        let snapshot = _workstreams
        lock.unlock()

        let cutoff = since ?? Date().addingTimeInterval(-24 * 60 * 60)
        // shipped: workstreams emitting at least one decision in the window
        // active:  workstreams with at least one event in the window
        // blocked / needs_attention: workstreams with the attention flag set
        let shipped = snapshot.filter { ws in
            let evs = eventsByWorkstream[ws.id] ?? []
            return evs.contains { e in
                e.ts >= cutoff && e.type == .decision
            }
        }.count

        let active = snapshot.filter { ws in
            ws.status == .active &&
                (eventsByWorkstream[ws.id] ?? []).contains { $0.ts >= cutoff }
        }.count

        let blocked = snapshot.filter { $0.needsAttention }.count
        let needsAttention = blocked

        // Highlights: prioritise needs_attention, then by event count in window.
        let scored: [(Workstream, Int)] = snapshot.map { ws in
            let evs = eventsByWorkstream[ws.id] ?? []
            let inWindow = evs.filter { $0.ts >= cutoff }.count
            return (ws, inWindow)
        }
        let prioritised = scored.sorted { lhs, rhs in
            if lhs.0.needsAttention != rhs.0.needsAttention {
                return lhs.0.needsAttention && !rhs.0.needsAttention
            }
            return lhs.1 > rhs.1
        }

        let highlights: [DigestHighlight] = prioritised.prefix(5).compactMap { (ws, count) in
            // Skip workstreams with literally nothing happening in the window
            // and no attention flag.
            if !ws.needsAttention && count == 0 { return nil }
            let summary: String
            if ws.needsAttention {
                summary = "needs you" + (ws.currentSubgoal.map { " — \($0)" } ?? "")
            } else {
                let plural = count == 1 ? "" : "s"
                let conf = ws.latestConfidence
                    .map { "; confidence \(Int(($0 * 100).rounded()))%" } ?? ""
                summary = "\(count) event\(plural)\(conf)"
            }
            return DigestHighlight(
                workstreamID: ws.id,
                title: ws.title,
                summary: summary
            )
        }

        return Digest(
            since: cutoff,
            totals: DigestTotals(
                shipped: shipped,
                blocked: blocked,
                needsAttention: needsAttention,
                active: active
            ),
            highlights: highlights
        )
    }

    // MARK: - v1: handbook + skills

    func getHandbook() async throws -> String {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _handbook
    }

    func appendHandbookSkill(title: String,
                             body: String,
                             sourceWorkstreamID: String?,
                             sourceDecisionID: String?) async throws {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        let footer: String
        if let ws = sourceWorkstreamID, let dec = sourceDecisionID {
            footer = "\n\n_from \(ws) / \(dec)_\n"
        } else if let ws = sourceWorkstreamID {
            footer = "\n\n_from \(ws)_\n"
        } else {
            footer = "\n"
        }
        let separator = _handbook.isEmpty || _handbook.hasSuffix("\n\n") ? "" : "\n\n"
        _handbook += "\(separator)## \(title)\n\n\(body)\(footer)"
    }

    func listProposedSkills() async throws -> [SkillProposal] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _proposedSkills.filter { $0.status == .proposed }
    }

    func promoteSkill(id: String) async throws -> SkillProposal {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        guard let idx = _proposedSkills.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            throw DaemonError.badResponse(404)
        }
        let old = _proposedSkills[idx]
        // Mirrors the daemon's slugify: lowercase, non-alphanumerics → "-".
        let slug = old.title.lowercased()
            .map { $0.isLetter || $0.isNumber ? String($0) : "-" }
            .joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let updated = SkillProposal(
            id: old.id,
            workstreamID: old.workstreamID,
            title: old.title,
            body: old.body,
            sourceDecisionID: old.sourceDecisionID,
            proposedAt: old.proposedAt,
            status: .promoted,
            teamBrainPath: teamBrainDir.map { "\($0)/.agents/skills/\(slug.isEmpty ? "promoted-skill" : slug)/SKILL.md" }
        )
        _proposedSkills[idx] = updated
        // Append into the handbook so the mock matches the live daemon's
        // promote-into-handbook contract.
        let footer = "\n\n_from \(old.workstreamID)" +
            (old.sourceDecisionID.map { " / \($0)" } ?? "") + "_\n"
        let separator = _handbook.isEmpty || _handbook.hasSuffix("\n\n") ? "" : "\n\n"
        _handbook += "\(separator)## \(old.title)\n\n\(old.body)\(footer)"
        lock.unlock()
        return updated
    }

    func dismissSkill(id: String) async throws -> SkillProposal {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _proposedSkills.firstIndex(where: { $0.id == id }) else {
            throw DaemonError.badResponse(404)
        }
        let old = _proposedSkills[idx]
        let updated = SkillProposal(
            id: old.id,
            workstreamID: old.workstreamID,
            title: old.title,
            body: old.body,
            sourceDecisionID: old.sourceDecisionID,
            proposedAt: old.proposedAt,
            status: .dismissed
        )
        _proposedSkills[idx] = updated
        return updated
    }

    // MARK: - v1.1: reports + scheduler

    /// Read-only snapshot of the current reports list (mock only).
    var reportsSnapshot: [Report] {
        lock.lock()
        defer { lock.unlock() }
        return _reports
    }

    /// Read-only snapshot of the current scheduler config (mock only).
    var schedulerJobsSnapshot: [SchedulerJob] {
        lock.lock()
        defer { lock.unlock() }
        return _schedulerJobs
    }

    func listReportPresets() async throws -> [ReportPreset] {
        try? await Task.sleep(for: simulatedLatency)
        return _reportPresets
    }

    /// Always succeeds. Synthesises a realistic-looking report from the given
    /// workstream ids + audience preset/freetext, persists it (with whatever
    /// status the params imply: saved=true ⇒ .saved, otherwise .draft), and
    /// returns the persisted record. Mirrors the live daemon's contract.
    func generateReport(_ params: GenerateReportParams) async throws -> Report {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        let workstreamSnapshot = _workstreams
        lock.unlock()

        let now = Date()
        let since = params.since ?? now.addingTimeInterval(-7 * 24 * 60 * 60)
        let until = params.until ?? now

        let titleWindowFmt = DateFormatter()
        titleWindowFmt.dateFormat = "yyyy-MM-dd"

        let pickedTitles: [String] = params.workstreamIDs.compactMap { id in
            workstreamSnapshot.first(where: { $0.id == id })?.title
        }

        let bodyMD = Self.synthesiseBody(
            workstreamIDs: params.workstreamIDs,
            workstreamTitles: pickedTitles,
            audiencePreset: params.audiencePreset,
            audienceFreetext: params.audienceFreetext,
            since: since,
            until: until
        )

        let title = params.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? "Weekly update — \(titleWindowFmt.string(from: until))"

        let status: ReportStatus = params.save ? .saved : .draft

        let report = Report(
            id: "rep_mock_\(UUID().uuidString.prefix(8))",
            title: title,
            audiencePreset: params.audiencePreset,
            audienceFreetext: params.audienceFreetext,
            periodSince: since,
            periodUntil: until,
            workstreamIDs: params.workstreamIDs,
            provider: params.provider,
            model: params.model,
            bodyMD: bodyMD,
            status: status,
            generatedAt: now,
            savedAt: params.save ? now : nil
        )

        if params.save {
            lock.lock()
            _reports.insert(report, at: 0)
            lock.unlock()
        }
        return report
    }

    func listReports(status: ReportStatus?) async throws -> [Report] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        let filtered: [Report]
        if let status {
            filtered = _reports.filter { $0.status == status }
        } else {
            filtered = _reports
        }
        return filtered.sorted {
            ($0.savedAt ?? $0.generatedAt) > ($1.savedAt ?? $1.generatedAt)
        }
    }

    func getReport(id: String) async throws -> Report {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let report = _reports.first(where: { $0.id == id }) else {
            throw DaemonError.badResponse(404)
        }
        return report
    }

    func updateReport(id: String, fields: ReportUpdateFields) async throws -> Report {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _reports.firstIndex(where: { $0.id == id }) else {
            throw DaemonError.badResponse(404)
        }
        let old = _reports[idx]
        let nextStatus = fields.status ?? old.status
        let nextSavedAt: Date?
        if let newStatus = fields.status, newStatus == .saved, old.status != .saved {
            nextSavedAt = Date()
        } else if let newStatus = fields.status, newStatus != .saved {
            // Moving away from saved — clear savedAt to mirror the daemon.
            nextSavedAt = nil
        } else {
            nextSavedAt = old.savedAt
        }
        let updated = Report(
            id: old.id,
            title: fields.title ?? old.title,
            audiencePreset: old.audiencePreset,
            audienceFreetext: old.audienceFreetext,
            periodSince: old.periodSince,
            periodUntil: old.periodUntil,
            workstreamIDs: old.workstreamIDs,
            provider: old.provider,
            model: old.model,
            bodyMD: fields.bodyMD ?? old.bodyMD,
            status: nextStatus,
            generatedAt: old.generatedAt,
            savedAt: nextSavedAt
        )
        _reports[idx] = updated
        return updated
    }

    func deleteReport(id: String) async throws -> Report {
        // Soft-delete: flip to archived, mirror updateReport(.archived).
        return try await updateReport(id: id, fields: ReportUpdateFields(status: .archived))
    }

    // MARK: - v1.5: provider settings

    /// In-memory mirror of the daemon's persisted settings file. Defaults
    /// match `SettingsStore`'s fallbacks (Ollama, qwen3:4b, no API key).
    /// Tests can verify roundtrips by inspecting `settingsSnapshot`.
    private var _settings: ProviderSettings = ProviderSettings(
        headlineProvider: .ollama,
        headlineModel: "qwen3:4b",
        ollamaURL: "http://localhost:11434",
        anthropicAPIKeyConfigured: false,
        linearAPIKeyConfigured: false,
        localLLMStartCommand: ""
    )
    /// Captured cleartext key for tests; never returned via the protocol.
    private var _settingsAnthropicKey: String?
    private var _settingsLinearKey: String?
    /// In-memory mirror of `workstream_links`. Test-only inspection via
    /// `linksSnapshot`.
    private var _links: [String: WorkstreamLink] = [:]
    var linksSnapshot: [String: WorkstreamLink] {
        lock.lock()
        defer { lock.unlock() }
        return _links
    }

    var settingsSnapshot: ProviderSettings {
        lock.lock()
        defer { lock.unlock() }
        return _settings
    }

    func getSettings() async throws -> ProviderSettings {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _settings
    }

    func patchSettings(_ patch: ProviderSettingsPatch) async throws -> ProviderSettings {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        if let p = patch.headlineProvider { _settings.headlineProvider = p }
        if let m = patch.headlineModel { _settings.headlineModel = m }
        if let u = patch.ollamaURL { _settings.ollamaURL = u }
        if let key = patch.anthropicAPIKey {
            // Empty string clears, anything else sets.
            if key.isEmpty {
                _settingsAnthropicKey = nil
                _settings.anthropicAPIKeyConfigured = false
            } else {
                _settingsAnthropicKey = key
                _settings.anthropicAPIKeyConfigured = true
            }
        }
        if let key = patch.linearAPIKey {
            if key.isEmpty {
                _settingsLinearKey = nil
                _settings.linearAPIKeyConfigured = false
            } else {
                _settingsLinearKey = key
                _settings.linearAPIKeyConfigured = true
            }
        }
        if let cmd = patch.localLLMStartCommand {
            // Same semantics as the daemon: empty string clears.
            _settings.localLLMStartCommand = cmd
        }
        return _settings
    }

    // MARK: - v1.2: Linear-link UI

    func getWorkstreamLink(workstreamID: String) async throws -> WorkstreamLink? {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _links[workstreamID]
    }

    func linkWorkstream(workstreamID: String,
                        trackerKind: String,
                        issueIdentifier: String) async throws -> WorkstreamLink {
        try? await Task.sleep(for: simulatedLatency)
        // Simulate the daemon's identifier-resolution failure mode so views
        // can exercise the "not found" branch under the mock.
        if issueIdentifier == "ENG-404" {
            throw DaemonError.badResponse(400)
        }
        lock.lock()
        defer { lock.unlock() }
        let link = WorkstreamLink(
            workstreamID: workstreamID,
            trackerKind: trackerKind,
            issueID: "lin_\(issueIdentifier)",
            issueIdentifier: issueIdentifier,
            issueURL: "https://linear.app/x/issue/\(issueIdentifier)",
            lastSeenState: "In Progress",
            lastSyncedAt: nil,
            createdAt: Date()
        )
        _links[workstreamID] = link
        return link
    }

    func unlinkWorkstream(workstreamID: String) async throws {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        _links.removeValue(forKey: workstreamID)
    }

    // MARK: - v1.4.6: Diagnostics tab

    /// Captured call-counts + canned responses so tests can verify the
    /// Diagnostics view fires the right RPCs without a daemon. Mutators
    /// run under `lock`; readers snapshot.
    private var _killLLMCalls: Int = 0
    private var _restartLLMCalls: Int = 0
    private var _restartDaemonCalls: Int = 0
    /// Pre-canned response for `killLLM()`; tests overwrite via the
    /// `setKillLLMResult` helper. Default = "nothing was running".
    private var _killLLMResult: KillLLMResult = KillLLMResult(
        killed: nil, escalated: false, error: nil
    )
    /// Pre-canned response for `restartLLM()`. Default = success.
    private var _restartLLMResult: RestartLLMResult = RestartLLMResult(
        killedPID: 4242, started: true, error: nil
    )
    /// Pre-canned response for `restartDaemon()`. Default = the three
    /// production tickers — mirrors the live daemon's restart payload.
    private var _restartDaemonResult: RestartDaemonResult = RestartDaemonResult(
        restarted: ["headliner", "subgoal_synth", "linear_sync"]
    )
    /// v1.4.13 — pre-canned response for `pullModel()`. Default = ok.
    private var _pullModelResult: PullModelResult = PullModelResult(
        ok: true, exitCode: 0, output: "success\n", error: nil
    )
    private var _pullModelCalls: [String] = []
    /// When non-nil, the next `killLLM` / `restartLLM` / `restartDaemon`
    /// call throws this error instead of returning the canned result.
    /// Tests use this to exercise the Diagnostics view's error toast.
    private var _diagnosticsError: Error?

    var killLLMCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _killLLMCalls
    }
    var restartLLMCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _restartLLMCalls
    }
    var restartDaemonCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _restartDaemonCalls
    }
    func setKillLLMResult(_ result: KillLLMResult) {
        lock.lock(); defer { lock.unlock() }
        _killLLMResult = result
    }
    func setRestartLLMResult(_ result: RestartLLMResult) {
        lock.lock(); defer { lock.unlock() }
        _restartLLMResult = result
    }
    func setRestartDaemonResult(_ result: RestartDaemonResult) {
        lock.lock(); defer { lock.unlock() }
        _restartDaemonResult = result
    }
    func setPullModelResult(_ result: PullModelResult) {
        lock.lock(); defer { lock.unlock() }
        _pullModelResult = result
    }
    var pullModelCalls: [String] {
        lock.lock(); defer { lock.unlock() }
        return _pullModelCalls
    }
    func setDiagnosticsError(_ error: Error?) {
        lock.lock(); defer { lock.unlock() }
        _diagnosticsError = error
    }

    func killLLM() async throws -> KillLLMResult {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        _killLLMCalls += 1
        let err = _diagnosticsError
        let result = _killLLMResult
        lock.unlock()
        if let err { throw err }
        return result
    }

    func restartLLM() async throws -> RestartLLMResult {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        _restartLLMCalls += 1
        let err = _diagnosticsError
        let result = _restartLLMResult
        lock.unlock()
        if let err { throw err }
        return result
    }

    func restartDaemon() async throws -> RestartDaemonResult {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        _restartDaemonCalls += 1
        let err = _diagnosticsError
        let result = _restartDaemonResult
        lock.unlock()
        if let err { throw err }
        return result
    }

    func pullModel(_ model: String) async throws -> PullModelResult {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        _pullModelCalls.append(model)
        let err = _diagnosticsError
        let result = _pullModelResult
        lock.unlock()
        if let err { throw err }
        return result
    }

    func listSchedulerJobs() async throws -> [SchedulerJob] {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        return _schedulerJobs
    }

    func updateSchedulerJob(id: String,
                            fields: SchedulerJobUpdateFields) async throws -> SchedulerJob {
        try? await Task.sleep(for: simulatedLatency)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = _schedulerJobs.firstIndex(where: { $0.id == id }) else {
            throw DaemonError.badResponse(404)
        }
        let old = _schedulerJobs[idx]
        let updated = SchedulerJob(
            id: old.id,
            enabled: fields.enabled ?? old.enabled,
            cron: fields.cron ?? old.cron,
            audiencePreset: fields.audiencePreset ?? old.audiencePreset,
            provider: fields.provider ?? old.provider,
            model: fields.model ?? old.model,
            nextFireAt: old.nextFireAt
        )
        _schedulerJobs[idx] = updated
        return updated
    }

    /// Realistic-ish stub. Builds a few sections of plausible Markdown so the
    /// preview / Updates surface have something to show without a daemon.
    private static func synthesiseBody(
        workstreamIDs: [String],
        workstreamTitles: [String],
        audiencePreset: String?,
        audienceFreetext: String?,
        since: Date,
        until: Date
    ) -> String {
        let dayFmt = DateFormatter()
        dayFmt.dateFormat = "MMM d"

        let audienceLine: String
        if let freetext = audienceFreetext?.trimmingCharacters(in: .whitespacesAndNewlines),
           !freetext.isEmpty {
            audienceLine = "_For: \(freetext)_"
        } else if let preset = audiencePreset {
            audienceLine = "_Audience: \(preset.replacingOccurrences(of: "_", with: " "))_"
        } else {
            audienceLine = "_Audience: executive_"
        }

        let bullets: [String]
        if workstreamTitles.isEmpty {
            bullets = ["- No workstreams selected — empty draft."]
        } else {
            bullets = workstreamTitles.prefix(6).enumerated().map { (i, title) in
                let progress = ["shipping", "in flight", "blocked on review", "ramping",
                                "stalled", "wrapping up"][i % 6]
                return "- **\(title)** — \(progress); 2 decisions landed this week."
            }
        }

        return """
        # Weekly update

        \(audienceLine)
        _Window: \(dayFmt.string(from: since)) – \(dayFmt.string(from: until))_

        ## Highlights

        \(bullets.joined(separator: "\n"))

        ## Risks & asks

        - One workstream is blocked on a cross-team review — I'll chase tomorrow.
        - No infra incidents this week.

        ## Next week

        - Land the open decisions on \(workstreamTitles.first ?? "the active workstream").
        - Begin scoping the next cross-team migration.
        """
    }

    /// Demo data never changes, so this stays open and silent; finishing would
    /// make followers reconnect forever.
    func openAllEvents() async -> AsyncStream<Event>? {
        AsyncStream { _ in }
    }

    func streamEvents(workstreamID: String) -> AsyncStream<Event> {
        let events = eventsByWorkstream[workstreamID] ?? []
        return AsyncStream { continuation in
            let task = Task {
                for e in events.suffix(8) {
                    try? await Task.sleep(for: .milliseconds(400))
                    if Task.isCancelled { break }
                    continuation.yield(e)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
