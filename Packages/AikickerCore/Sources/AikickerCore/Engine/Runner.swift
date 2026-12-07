import Foundation

/// Marker prefix on every message aikicker sends to Devin.
public let kickPrefix = "[aikicker]"
private let transcriptForTriage = 30

public struct EngineDeps: Sendable {
    public var devin: any DevinAPI
    public var github: any GitHubAPI
    public var llm: any LLMAPI
    public var notifier: any Notifier
    public var commands: any CommandRunner
    public var log: @Sendable (String) -> Void
    public var now: @Sendable () -> Date

    public init(devin: any DevinAPI, github: any GitHubAPI, llm: any LLMAPI, notifier: any Notifier,
                commands: any CommandRunner = ShellCommandRunner(), log: @escaping @Sendable (String) -> Void,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.devin = devin
        self.github = github
        self.llm = llm
        self.notifier = notifier
        self.commands = commands
        self.log = log
        self.now = now
    }

    var checkDeps: CheckDeps { CheckDeps(github: github, llm: llm, commands: commands) }
}

public struct RunOptions: Sendable {
    public var dryRun = false
    /// Only process these target names.
    public var only: Set<String>?
    public init(dryRun: Bool = false, only: Set<String>? = nil) {
        self.dryRun = dryRun
        self.only = only
    }
}

public enum ActionKind: String, Codable, Sendable, CaseIterable {
    case skip, done, wait, kick, triage, escalate, create, forward, error
}

/// What the app shows about a session.
public struct SessionSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var url: String
    public var status: String
    public var statusDetail: String?
    public var pullRequests: Int
    public var updatedAt: Date
    public var acusConsumed: Double

    public init(_ s: DevinSession) {
        id = s.sessionId
        title = s.title
        url = s.url
        status = s.status
        statusDetail = s.statusDetail
        pullRequests = s.pullRequests.count
        updatedAt = s.updatedDate
        acusConsumed = s.acusConsumed
    }
}

public struct TargetOutcome: Codable, Equatable, Sendable, Identifiable {
    public var id: String { target }
    public var target: String
    public var action: ActionKind
    public var reason: String
    public var session: SessionSnapshot?
    public var repos: [String]
    public var discovered: Bool
    public var checks: [CheckResult]
    /// The policy the decision was made with (nil for discovery errors).
    public var policy: Policy?
    public var at: Date
    public var dryRun: Bool

    public var sessionUrl: String? { session?.url }
}

/// Run one monitoring tick over all targets (configured + discovered). Mutates `state`.
public func runOnce(_ config: ResolvedConfig, state: inout EngineState, deps: EngineDeps, options: RunOptions = RunOptions()) async -> [TargetOutcome] {
    var outcomes: [TargetOutcome] = []
    var targets = config.targets
    if !config.discover.isEmpty {
        do {
            let found = discoverTargets(config, sessions: try await deps.devin.listSessions(), state: state)
            deps.log("discovered \(found.count) session(s)\(found.isEmpty ? "" : ": \(found.map(\.name).joined(separator: ", "))")")
            targets += found
        } catch {
            let reason = "session discovery failed: \(error.localizedDescription)"
            deps.log("[discover] error: \(reason)")
            outcomes.append(TargetOutcome(target: "discover", action: .error, reason: reason, session: nil, repos: [],
                                          discovered: true, checks: [], policy: nil, at: deps.now(), dryRun: options.dryRun))
        }
    }

    for target in targets {
        if let only = options.only, !only.contains(target.name) { continue }
        if Task.isCancelled { break }
        var ts = state.targets[target.name] ?? TargetState()
        var outcome: TargetOutcome
        do {
            outcome = try await processTarget(target, &ts, state, deps, options)
        } catch {
            outcome = TargetOutcome(target: target.name, action: .error, reason: error.localizedDescription, session: nil,
                                    repos: target.repos, discovered: target.discovered, checks: [], policy: target.policy, at: deps.now(), dryRun: options.dryRun)
        }
        ts.lastCheckedAt = deps.now().isoString
        ts.lastSummary = "\(outcome.action.rawValue): \(outcome.reason)"
        state.targets[target.name] = ts
        deps.log("[\(target.name)] \(options.dryRun ? "(dry-run) " : "")\(outcome.action.rawValue): \(outcome.reason)")
        for c in outcome.checks {
            deps.log("[\(target.name)]   \(c.passed == nil ? "SKIP" : c.passed! ? "PASS" : "FAIL") \(c.label): \(c.detail)")
        }
        outcomes.append(outcome)
    }
    return outcomes
}

private func processTarget(_ target: Target, _ ts: inout TargetState, _ all: EngineState, _ deps: EngineDeps, _ opts: RunOptions) async throws -> TargetOutcome {
    let now = deps.now()
    let dry = opts.dryRun
    func out(_ action: ActionKind, _ reason: String, _ session: DevinSession?, _ checks: [CheckResult] = []) -> TargetOutcome {
        TargetOutcome(target: target.name, action: action, reason: reason, session: session.map(SessionSnapshot.init),
                      repos: target.repos, discovered: target.discovered, checks: checks, policy: target.policy, at: now, dryRun: dry)
    }

    if !target.enabled { return out(.skip, "target disabled", nil) }

    let hash = targetHash(target)
    func rearm(_ why: String, _ ts: inout TargetState) {
        deps.log("[\(target.name)] \(why); watching again")
        ts.doneAt = nil
        ts.doneBy = nil
        ts.goalHash = nil
    }
    if ts.doneAt != nil {
        if ts.goalHash != hash { rearm("the goal definition changed", &ts) }
        else if ts.doneBy == .human { return out(.skip, "marked done by a human at \(ts.doneAt!)", nil) }
        else if target.policy.keepAlive { rearm("keepAlive is on", &ts) }
    }

    // 1. Resolve the session.
    let session: DevinSession?
    if let id = target.devin.sessionId { session = try await deps.devin.getSession(id) }
    else { session = try await deps.devin.findLatestSession(tags: target.devin.tags) }
    if let session, session.sessionId != ts.sessionId {
        ts.sessionId = session.sessionId
        ts.kicks = 0
        ts.lastKickAt = nil
    }
    // Archived sessions are retired by a human: never wake them, not even with keepAlive.
    if session?.isArchived == true { return out(.skip, "session is archived", session) }
    let messages = session != nil ? try await deps.devin.listMessages(session!.sessionId) : []

    // A goal-met target comes back when the session moves on (new instructions or new work).
    if let doneAt = ts.doneAt {
        let doneDate = Date(iso: doneAt) ?? .distantPast
        if messages.contains(where: { $0.date > doneDate }) { rearm("new session activity since the goal was met", &ts) }
        else { return out(.skip, "goal already met at \(doneAt)", session) }
    }

    // 2. Escalation in progress: process human replies first.
    var forwarded = false
    if ts.escalation != nil {
        let res = try await handleEscalation(target, &ts, session, hash, deps, dry, now)
        if res == .done { return out(.done, "marked as done by a human", session) }
        forwarded = res == .forwarded
        if ts.escalation != nil, !ts.paused, let session, statusKey(session) != ts.escalation?.sessionStatusKey {
            try await closeEscalation(&ts, deps, dry, "Session state changed; aikicker resumes monitoring.")
        }
    }
    if ts.paused { return out(.skip, "paused by a human", session) }
    if forwarded { return out(.forward, "forwarded a human reply to Devin", session) }

    // 3. Evaluate the goal. Only verdicts used in this evaluation are kept, so the cache stays small.
    let cache = VerdictCache(ts.verdicts)
    let goal = try await evaluateGoal(CheckContext(target: target, session: session, messages: messages), deps: deps.checkDeps, cache: cache)
    if !dry { ts.verdicts = cache.used }

    if let esc = ts.escalation, !goal.met {
        return out(.wait, "waiting for a human: \(esc.reason)", session, goal.results)
    }

    // A session can be shared by several targets: honor another target's open escalation and the newest kick from any target.
    let others = session.map { s in all.targets.filter { $0.key != target.name && $0.value.sessionId == s.sessionId && $0.value.doneAt == nil } } ?? [:]
    if !goal.met, let escalatedBy = others.first(where: { $0.value.escalation != nil }) {
        return out(.wait, "target \(escalatedBy.key) is already waiting for a human on this session", session, goal.results)
    }
    let sharedLastKick = ([ts.lastKickAt] + others.values.map(\.lastKickAt)).compactMap { $0 }.max()

    // Progress since our last kick (a PR opened, merged or closed) means Devin is not stuck.
    let prSig = session.map(prSignature)
    if ts.kicks > 0, let atKick = ts.prSignatureAtKick, prSig != atKick {
        deps.log("[\(target.name)] pull requests changed since the last kick; resetting the kick count (\(ts.kicks))")
        ts.kicks = 0
        ts.prSignatureAtKick = prSig
    }
    // Once Devin has answered the last kick, the next kick need not wait for the cooldown.
    let answered = sharedLastKick.flatMap(Date.init(iso:)).map { since in messages.contains { $0.source == "devin" && $0.date > since } } ?? false

    // 4. Decide and act.
    var decisionState = ts
    decisionState.lastKickAt = answered ? nil : sharedLastKick
    let decision = decide(DecideInput(
        goalMet: goal.met,
        session: session,
        lastActivity: session.map { lastActivity($0, messages) },
        state: decisionState,
        policy: target.policy,
        sessionPinned: target.devin.sessionId != nil,
        now: now
    ))

    switch decision {
    case .done(let reason):
        if !dry {
            if ts.escalation != nil { try await closeEscalation(&ts, deps, dry, "✅ Goal met. Closing this escalation.") }
            ts.doneAt = now.isoString
            ts.doneBy = .goal
            ts.goalHash = hash
            try await deps.notifier.announce("✅ aikicker: goal met for `\(target.name)` (\(target.repos.joined(separator: ", ")))\(session.map { " — <\($0.url)>" } ?? "")")
        }
        return out(.done, reason, session, goal.results)

    case .wait(let reason):
        return out(.wait, reason, session, goal.results)

    case .kick(let reason, let afterGoal):
        guard let session else { throw TransportError(message: "unreachable: kick without session") }
        let message = afterGoal ? buildKeepGoingMessage(target, goal.results, reason) : buildKickMessage(target, goal.results, reason)
        try await kick(session, message, &ts, deps, dry, now)
        return out(.kick, reason, session, goal.results)

    case .triage(let reason):
        guard let session else { throw TransportError(message: "unreachable: triage without session") }
        let triage = try await deps.llm.triageWaiting(TriageInput(
            goal: target.goal.description,
            unmet: formatResults(goal.results.filter { $0.passed != true }),
            transcript: messages.suffix(transcriptForTriage).map { ($0.source, $0.message) },
            conversationId: conversationId(target: target.name, session: session.sessionId, purpose: "triage")
        ))
        if triage.needsHuman && target.policy.keepAlive {
            // Never let the session rest: Devin proceeds on its best assumption; humans are told.
            let question = triage.questionForHuman.nonEmpty ?? triage.reason
            let msg = [
                "\(kickPrefix) No human is available to answer right now: \(question)",
                "Do not wait for an answer. Make the most reasonable assumption and continue, or — if no assumption is safe — record this item as deferred (with what you need from a human) and move on to the rest of the remaining work.",
                "",
                "Status of the completion checks:",
                formatResults(goal.results),
                "",
                completionMandate(target),
            ].joined(separator: "\n")
            try await kick(session, msg, &ts, deps, dry, now)
            if !dry {
                try await deps.notifier.announce("ℹ️ aikicker: `\(target.name)` asked for a human (\(question)); keepAlive told Devin to proceed on its best assumption — <\(session.url)>")
            }
            return out(.kick, "\(reason); needs a human (\(triage.reason)), but keepAlive: told Devin to proceed", session, goal.results)
        }
        if triage.needsHuman {
            try await escalate(target, &ts, session, triage.reason, triage.questionForHuman.nonEmpty ?? triage.reason, deps, dry, now)
            return out(.escalate, triage.reason, session, goal.results)
        }
        let msg = [
            "\(kickPrefix) \(triage.messageToAgent.trimmingCharacters(in: .whitespacesAndNewlines))",
            "",
            "Status of the completion checks:",
            formatResults(goal.results),
            "",
            completionMandate(target),
        ].joined(separator: "\n")
        try await kick(session, msg, &ts, deps, dry, now)
        return out(.kick, "\(reason); no human needed: \(triage.reason)", session, goal.results)

    case .escalate(let reason, let question):
        try await escalate(target, &ts, session, reason, question, deps, dry, now)
        return out(.escalate, reason, session, goal.results)

    case .create(let reason):
        if dry { return out(.create, reason, session, goal.results) }
        let created = try await deps.devin.createSession(CreateSessionInput(
            prompt: target.devin.prompt ?? buildCreatePrompt(target, goal.results),
            title: "aikicker: \(target.name)",
            tags: target.devin.tags,
            repos: target.repos,
            playbookId: target.devin.playbookId,
            maxAcuLimit: target.devin.maxAcuLimit
        ))
        ts.sessionsCreated += 1
        ts.sessionId = created.sessionId
        ts.kicks = 0
        ts.lastKickAt = now.isoString
        return out(.create, "\(reason); created \(created.sessionId)", created, goal.results)
    }
}

private enum EscalationResult { case open, forwarded, done }

private func handleEscalation(_ target: Target, _ ts: inout TargetState, _ session: DevinSession?, _ hash: String,
                              _ deps: EngineDeps, _ dry: Bool, _ now: Date) async throws -> EscalationResult {
    guard let threadId = ts.escalation?.discordThreadId else { return .open }
    let replies = try await deps.notifier.fetchReplies(threadId: threadId, afterId: ts.escalation?.discordLastSeenId)
    if replies.isEmpty { return .open }
    if dry {
        deps.log("[\(target.name)] (dry-run) \(replies.count) unprocessed human repl\(replies.count == 1 ? "y" : "ies")")
        return .open
    }

    var toForward: [HumanReply] = []
    for reply in replies {
        ts.escalation?.discordLastSeenId = reply.id
        let command = reply.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if command == "!pause" {
            ts.paused = true
            try await deps.notifier.postToThread(threadId, "⏸️ Paused. aikicker will not kick or escalate until `!resume`.")
        } else if command == "!resume" {
            ts.paused = false
            ts.kicks = 0
            try await closeEscalation(&ts, deps, dry, "▶️ Resumed. aikicker continues monitoring.")
            return .open
        } else if command == "!done" {
            ts.doneAt = now.isoString
            ts.doneBy = .human
            ts.goalHash = hash
            ts.paused = false
            try await closeEscalation(&ts, deps, dry, "✅ Marked as done. aikicker stops watching this target.")
            return .done
        } else if !command.isEmpty {
            toForward.append(reply)
        }
    }
    if toForward.isEmpty { return .open }
    guard let session else {
        try await deps.notifier.postToThread(threadId, "⚠️ There is no Devin session to forward the reply to.")
        return .open
    }
    let body = toForward.map { "\($0.authorName): \($0.content)" }.joined(separator: "\n\n")
    try await deps.devin.sendMessage(session.sessionId, "\(kickPrefix) Reply from a human supervisor (via Discord):\n\n\(body)")
    // A human answered: give Devin a fresh kick budget and a cooldown before the next kick.
    ts.kicks = 0
    ts.lastKickAt = now.isoString
    try await closeEscalation(&ts, deps, dry, "📨 Forwarded to Devin: <\(session.url)>")
    return .forwarded
}

private func escalate(_ target: Target, _ ts: inout TargetState, _ session: DevinSession?, _ reason: String, _ question: String,
                      _ deps: EngineDeps, _ dry: Bool, _ now: Date) async throws {
    if dry { return }
    let opened = try await deps.notifier.openEscalation(EscalationNotice(
        target: target.name, repos: target.repos, sessionUrl: session?.url, reason: reason, question: question
    ))
    ts.escalation = Escalation(
        reason: reason,
        sessionId: session?.sessionId,
        openedAt: now.isoString,
        discordThreadId: opened.threadId,
        discordLastSeenId: opened.lastSeenId,
        sessionStatusKey: session.map(statusKey)
    )
}

private func closeEscalation(_ ts: inout TargetState, _ deps: EngineDeps, _ dry: Bool, _ note: String) async throws {
    if dry { return }
    let threadId = ts.escalation?.discordThreadId
    ts.escalation = nil
    if let threadId { try await deps.notifier.postToThread(threadId, note) }
}

private func kick(_ session: DevinSession, _ message: String, _ ts: inout TargetState, _ deps: EngineDeps, _ dry: Bool, _ now: Date) async throws {
    if dry { return }
    try await deps.devin.sendMessage(session.sessionId, message)
    ts.kicks += 1
    ts.lastKickAt = now.isoString
    ts.prSignatureAtKick = prSignature(session)
}

/// Fingerprint of the session's PRs and their states.
public func prSignature(_ session: DevinSession) -> String {
    let text = session.pullRequests.map { "\($0.prUrl)=\($0.prState ?? "")" }.sorted().joined(separator: "\n")
    return sha256Hex(Data(text.utf8), length: 16)
}

public func buildKickMessage(_ target: Target, _ results: [CheckResult], _ reason: String) -> String {
    var lines = ["\(kickPrefix) The task is not complete yet (\(reason)).", ""]
    if let goal = target.goal.description?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty {
        lines += ["Goal:", goal, ""]
    }
    lines += ["Status of the completion checks:", formatResults(results), "", completionMandate(target)]
    return lines.joined(separator: "\n")
}

/// Kick for keepAlive targets whose completion checks already pass.
public func buildKeepGoingMessage(_ target: Target, _ results: [CheckResult], _ reason: String) -> String {
    [
        "\(kickPrefix) Keep going — this session should not rest (\(reason)).",
        "",
        "Status of the completion checks:",
        formatResults(results),
        "",
        "Even if you believe the work is complete, do not stop: re-verify the whole project against your original instructions (and the goal, if any), close any gap, deferred item or unmerged PR you find, then pick the next most valuable improvement — performance, correctness, edge cases, tests, robustness, documentation — and keep landing them one after another.",
        completionMandate(target),
    ].joined(separator: "\n")
}

/// Appended to every kick: the objective is finishing the whole project, not the next step.
public func completionMandate(_ target: Target) -> String {
    if target.policy.keepAlive {
        return [
            "This project has no finish line: carry everything in your original instructions through, and once the planned features are done, keep improving the project — performance, correctness, edge cases, tests, robustness and documentation. Never treat the current step or PR as the end.",
            "Keep going through all of the remaining work one item after another, without stopping between steps. Do not end your turn to wait for a reminder, a review or confirmation; use your best judgment.",
            "Do not stop at all: if something can only be provided by a human (credentials, access, a product decision), record it as deferred with exactly what is needed, work around it if you safely can, and continue with everything else.",
        ].joined(separator: "\n")
    }
    let objective = target.goal.description != nil
        ? "The objective is to fully achieve the goal above"
        : "The objective of this session is to complete the entire project described in your original instructions"
    return [
        "\(objective) — not just the current step or PR.",
        "Keep going through all of the remaining work (next PRs, next phases or cohorts, fixes for failing checks) one after another, without stopping between steps. Do not end your turn after a step to wait for a reminder or for confirmation; use your best judgment on anything within the task.",
        "Only stop when the whole project is complete and nothing is left, or when you are truly blocked on something only a human can provide (credentials, access, a product decision) — in that case say so explicitly and explain exactly what you need.",
    ].joined(separator: "\n")
}

public func buildCreatePrompt(_ target: Target, _ results: [CheckResult]) -> String {
    [
        "Repositories: \(target.repos.joined(separator: ", "))",
        "",
        "Goal:",
        (target.goal.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        "",
        "The task is complete only when all of these acceptance checks pass:",
        formatResults(results),
        "",
        "Work autonomously. Open a pull request for your changes. Ask a human only if you need something only a human can provide.",
    ].joined(separator: "\n")
}

func statusKey(_ s: DevinSession) -> String { "\(s.sessionId):\(s.status):\(s.statusDetail ?? "")" }

/// Fingerprint of the parts of a target that define "done".
public func targetHash(_ t: Target) -> String {
    struct Key: Encodable { var repos: [String]; var goal: GoalConfig; var sessionId: String?; var tags: [String] }
    return stableHash(Key(repos: t.repos, goal: t.goal, sessionId: t.devin.sessionId, tags: t.devin.tags), length: 16)
}
