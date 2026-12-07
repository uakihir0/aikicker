import Foundation

public struct CheckResult: Codable, Equatable, Sendable, Hashable {
    public var label: String
    /// nil = not evaluated (skipped because an earlier check failed, or Devin is still working).
    public var passed: Bool?
    public var detail: String
    public init(label: String, passed: Bool?, detail: String) {
        self.label = label
        self.passed = passed
        self.detail = detail
    }
}

public struct GoalResult: Sendable, Equatable {
    public var met: Bool
    public var results: [CheckResult]
}

public struct CommandResult: Sendable, Equatable {
    public var exitCode: Int32
    public var output: String
    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public protocol CommandRunner: Sendable {
    func run(_ command: String, cwd: String?, timeout: TimeInterval) async -> CommandResult
}

/// Runs commands through the user's login shell (so PATH matches the terminal).
public struct ShellCommandRunner: CommandRunner {
    public init() {}

    public func run(_ command: String, cwd: String?, timeout: TimeInterval) async -> CommandResult {
        await withCheckedContinuation { (cont: CheckedContinuation<CommandResult, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
            process.arguments = ["-l", "-c", command]
            if let cwd = cwd.nonEmpty {
                process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
            }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            let output = OutputBuffer()
            pipe.fileHandleForReading.readabilityHandler = { h in output.append(h.availableData) }
            let timedOut = Flag()
            process.terminationHandler = { p in
                pipe.fileHandleForReading.readabilityHandler = nil
                output.append(pipe.fileHandleForReading.readDataToEndOfFile())
                var text = output.text
                if timedOut.value { text += "\n(timed out)" }
                cont.resume(returning: CommandResult(exitCode: timedOut.value ? 124 : p.terminationStatus, output: text))
            }
            do {
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: CommandResult(exitCode: 127, output: error.localizedDescription))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    timedOut.value = true
                    process.terminate()
                }
            }
        }
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.withLock { data.append(d) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Reuses LLM verdicts while their input is unchanged; records which ones were used.
public final class VerdictCache: @unchecked Sendable {
    private let stored: [String: GoalVerdict]
    public private(set) var used: [String: GoalVerdict] = [:]

    public init(_ stored: [String: GoalVerdict] = [:]) { self.stored = stored }

    func get(_ key: String) -> GoalVerdict? {
        guard let v = stored[key] ?? used[key] else { return nil }
        used[key] = v
        return v
    }

    func set(_ key: String, _ v: GoalVerdict) { used[key] = v }
}

public struct CheckDeps: Sendable {
    public var github: any GitHubAPI
    public var llm: any LLMAPI
    public var commands: any CommandRunner
    public init(github: any GitHubAPI, llm: any LLMAPI, commands: any CommandRunner) {
        self.github = github
        self.llm = llm
        self.commands = commands
    }
}

public struct CheckContext: Sendable {
    public var target: Target
    public var session: DevinSession?
    /// Session transcript (oldest first); used as evidence for LLM checks.
    public var messages: [DevinMessage]
    public init(target: Target, session: DevinSession?, messages: [DevinMessage]) {
        self.target = target
        self.session = session
        self.messages = messages
    }
}

private struct RepoPull {
    var repo: String
    var pr: PullRequest
}

/// Memoizes PR lookups within one evaluation.
private final class PullCache: @unchecked Sendable {
    private var cache: [String: PullRequest?] = [:]
    let github: any GitHubAPI
    init(_ github: any GitHubAPI) { self.github = github }
    func get(_ repo: String, _ n: Int) async throws -> PullRequest? {
        let key = "\(repo.lowercased())#\(n)"
        if let hit = cache[key] { return hit }
        let pr = try await github.getPull(repo, n)
        cache[key] = .some(pr)
        return pr
    }
}

/// Statuses in which the agent is still busy; judging its conversation then is pointless.
private let busyStatuses: Set<String> = ["new", "claimed", "resuming"]

/// Evaluate a target's goal. Deterministic checks run first; LLM checks (`llm`, `session`)
/// run only if all of them pass. With no checks configured, a single `session` check is used.
public func evaluateGoal(_ ctx: CheckContext, deps: CheckDeps, cache: VerdictCache) async throws -> GoalResult {
    let checks = ctx.target.goal.checks.isEmpty ? [Check(type: .session)] : ctx.target.goal.checks
    let isLLM = { (c: Check) in c.type == .llm || c.type == .session }
    let pulls = PullCache(deps.github)

    var results: [CheckResult] = []
    for check in checks where !isLLM(check) {
        results.append(try await runDeterministic(check, ctx, deps, pulls))
    }

    let allPassed = results.allSatisfy { $0.passed == true }
    for check in checks where isLLM(check) {
        if check.type == .session {
            let label = check.criterion.nonEmpty.map { "session: \(oneLine($0, 70))" } ?? "session: Devin finished with nothing left to do"
            if !allPassed {
                results.append(CheckResult(label: label, passed: nil, detail: "skipped until the other checks pass"))
                continue
            }
            results.append(try await runSessionCheck(check, label, ctx, deps, cache))
            continue
        }
        let criterion = check.criterion.nonEmpty ?? ctx.target.goal.description ?? "The task given in the session is complete."
        let label = "llm: \(oneLine(criterion, 80))"
        if !allPassed {
            results.append(CheckResult(label: label, passed: nil, detail: "skipped until the other checks pass"))
            continue
        }
        let evidence = try await buildEvidence(ctx, deps, pulls, results)
        let input = GoalJudgeInput(
            goal: ctx.target.goal.description ?? "The task given in the session's initial instructions.",
            criterion: criterion,
            evidence: evidence,
            conversationId: conversationId(target: ctx.target.name, session: ctx.session?.sessionId, purpose: "judge")
        )
        let key = "llm:" + stableHash(input, length: 24)
        let (verdict, cached) = try await cachedVerdict(cache, key) { try await deps.llm.judgeGoal(input) }
        results.append(CheckResult(label: label, passed: verdict.met, detail: verdict.reason + (cached ? " (cached)" : "")))
    }
    return GoalResult(met: results.allSatisfy { $0.passed == true }, results: results)
}

private func cachedVerdict(_ cache: VerdictCache, _ key: String, _ ask: () async throws -> GoalVerdict) async throws -> (GoalVerdict, Bool) {
    if let hit = cache.get(key) { return (hit, true) }
    let v = try await ask()
    cache.set(key, v)
    return (v, false)
}

private func runSessionCheck(_ check: Check, _ label: String, _ ctx: CheckContext, _ deps: CheckDeps, _ cache: VerdictCache) async throws -> CheckResult {
    guard let s = ctx.session else { return CheckResult(label: label, passed: false, detail: "no Devin session") }
    if busyStatuses.contains(s.status) || (s.status == "running" && (s.statusDetail ?? "working") == "working") {
        return CheckResult(label: label, passed: nil, detail: "Devin is still working; judged once it stops")
    }
    if ctx.messages.isEmpty { return CheckResult(label: label, passed: false, detail: "the session has no messages yet") }

    let input = SessionJudgeInput(
        goal: ctx.target.goal.description,
        criterion: check.criterion.nonEmpty,
        status: "\(s.status)/\(s.statusDetail ?? "-")",
        transcript: formatTranscript(ctx.messages, recent: check.recentMessages),
        conversationId: conversationId(target: ctx.target.name, session: s.sessionId, purpose: "session")
    )
    // The status is left out of the cache key: suspension after inactivity alone does not change the verdict.
    var keyInput = input
    keyInput.status = ""
    let key = "session:" + stableHash(keyInput, length: 24)
    let (verdict, cached) = try await cachedVerdict(cache, key) { try await deps.llm.judgeSession(input) }
    return CheckResult(label: label, passed: verdict.met, detail: verdict.reason + (cached ? " (cached)" : ""))
}

/// First instruction plus the most recent messages, labeled and time-stamped.
public func formatTranscript(_ messages: [DevinMessage], recent: Int) -> String {
    func fmt(_ m: DevinMessage) -> String {
        let who = m.source == "devin" ? "Devin" : m.message.hasPrefix(kickPrefix) ? "aikicker" : (m.username ?? "User")
        return "--- \(who) @ \(m.date.isoString)\n\(m.message)"
    }
    let firstUser = messages.firstIndex { $0.source != "devin" }
    let tailStart = max(0, messages.count - recent)
    var parts: [String] = []
    if let firstUser, firstUser < tailStart {
        parts += ["[initial instructions]", fmt(messages[firstUser])]
        let omitted = tailStart - firstUser - 1
        if omitted > 0 { parts.append("[\(omitted) message(s) omitted]") }
    }
    parts += messages[tailStart...].map(fmt)
    let text = parts.joined(separator: "\n\n")
    return text.count <= maxEvidenceChars
        ? text
        : "[transcript truncated to the last \(maxEvidenceChars) characters]\n\(text.suffix(maxEvidenceChars))"
}

private func runDeterministic(_ check: Check, _ ctx: CheckContext, _ deps: CheckDeps, _ pulls: PullCache) async throws -> CheckResult {
    let checkRepo = check.repo.nonEmpty
    switch check.type {
    case .pr:
        let label = "pr\(checkRepo.map { " (\($0))" } ?? ""): \(check.state.rawValue)"
        let resolved: [RepoPull]
        switch try await resolvePrs(checkRepo, check.number, ctx, pulls) {
        case .failure(let msg): return CheckResult(label: label, passed: false, detail: msg.message)
        case .success(let r): resolved = r
        }
        var bad: [String] = [], good: [String] = []
        for rp in resolved {
            let ref = "\(rp.repo)#\(rp.pr.number)"
            if check.state == .merged {
                if rp.pr.merged { good.append("\(ref) is merged") } else { bad.append("\(ref) is \(rp.pr.state), not merged (\(rp.pr.htmlUrl))") }
            } else if rp.pr.state == "open" || rp.pr.merged {
                good.append("\(ref) is \(rp.pr.merged ? "merged" : "open")")
            } else {
                bad.append("\(ref) was closed without merging (\(rp.pr.htmlUrl))")
            }
        }
        return bad.isEmpty
            ? CheckResult(label: label, passed: true, detail: good.joined(separator: "; "))
            : CheckResult(label: label, passed: false, detail: bad.joined(separator: "; "))

    case .ci:
        let scope = checkRepo.map { " (\($0))" } ?? ""
        let label = check.required.isEmpty ? "ci\(scope): all checks green" : "ci\(scope): \(check.required.joined(separator: ", "))"
        let resolved: [RepoPull]
        switch try await resolvePrs(checkRepo, check.number, ctx, pulls) {
        case .failure(let msg): return CheckResult(label: label, passed: false, detail: msg.message)
        case .success(let r): resolved = r
        }
        var bad: [String] = [], good: [String] = []
        for rp in resolved {
            let r = try await ciStatus(rp, check.required, deps)
            if r.passed { good.append(r.detail) } else { bad.append(r.detail) }
        }
        return bad.isEmpty
            ? CheckResult(label: label, passed: true, detail: good.joined(separator: "; "))
            : CheckResult(label: label, passed: false, detail: bad.joined(separator: "; "))

    case .file:
        // Config validation guarantees `repo` is set when the target has several repos.
        guard let repo = checkRepo ?? ctx.target.repos.first else {
            return CheckResult(label: "file: \(check.path)", passed: false, detail: "the target has no repository")
        }
        let ref = check.ref.nonEmpty
        let location = "\(ctx.target.repos.count > 1 ? "\(repo):" : "")\(check.path)\(ref.map { "@\($0)" } ?? "")"
        let label = "file: \(location)"
        let content = try await deps.github.getFile(repo, check.path, ref: ref)
        if !check.exists {
            return content == nil
                ? CheckResult(label: label, passed: true, detail: "\(location) is absent")
                : CheckResult(label: label, passed: false, detail: "\(location) should not exist")
        }
        guard let content else { return CheckResult(label: label, passed: false, detail: "\(location) does not exist") }
        if let needle = check.contains.nonEmpty, !content.contains(needle) {
            return CheckResult(label: label, passed: false, detail: "\(location) does not contain \"\(needle)\"")
        }
        if let pattern = check.matches.nonEmpty {
            let re = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            if re.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)) == nil {
                return CheckResult(label: label, passed: false, detail: "\(location) does not match /\(pattern)/")
            }
        }
        return CheckResult(label: label, passed: true, detail: "\(location) satisfies the check")

    case .command:
        let label = "command: \(oneLine(check.run, 60))"
        let res = await deps.commands.run(check.run, cwd: check.cwd, timeout: TimeInterval(check.timeoutSeconds))
        let tail = res.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false).suffix(20).joined(separator: "\n")
        return res.exitCode == 0
            ? CheckResult(label: label, passed: true, detail: "exited with 0")
            : CheckResult(label: label, passed: false, detail: "exited with \(res.exitCode)\(tail.isEmpty ? "" : ":\n\(tail)")")

    case .llm, .session:
        preconditionFailure("LLM checks are evaluated separately")
    }
}

private func ciStatus(_ rp: RepoPull, _ required: [String], _ deps: CheckDeps) async throws -> (passed: Bool, detail: String) {
    let ref = "\(rp.repo)#\(rp.pr.number)"
    let runs = try await deps.github.listChecks(rp.repo, rp.pr.head.sha)
    let relevant = required.isEmpty ? runs : runs.filter { required.contains($0.name) }
    let missing = required.filter { name in !runs.contains { $0.name == name } }
    if !missing.isEmpty { return (false, "missing checks on \(ref): \(missing.joined(separator: ", "))") }
    if relevant.isEmpty { return (false, "no CI checks reported on \(ref)") }
    let failed = relevant.filter { $0.status == "completed" && !["success", "neutral", "skipped"].contains($0.conclusion ?? "") }
    if !failed.isEmpty {
        return (false, "failing on \(ref): \(failed.map { "\($0.name) (\($0.conclusion ?? "null"))" }.joined(separator: ", "))")
    }
    let pending = relevant.filter { $0.status != "completed" }
    if !pending.isEmpty { return (false, "still running on \(ref): \(pending.map(\.name).joined(separator: ", "))") }
    return (true, "\(relevant.count) check(s) green on \(ref)")
}

private struct Message: Error { let message: String }

/// PRs a pr/ci check refers to.
/// - `number`: that PR (in `repo`, or the target's only repo).
/// - `repo`: the newest PR the session reported in that repo.
/// - neither: the newest reported PR in each target repo that has one.
private func resolvePrs(_ repo: String?, _ number: Int?, _ ctx: CheckContext, _ pulls: PullCache) async throws -> Result<[RepoPull], Message> {
    if let number {
        guard let r = repo ?? ctx.target.repos.first else { return .failure(Message(message: "the target has no repository")) }
        guard let pr = try await pulls.get(r, number) else { return .failure(Message(message: "PR #\(number) not found in \(r)")) }
        return .success([RepoPull(repo: r, pr: pr)])
    }
    let repos = repo.map { [$0] } ?? ctx.target.repos
    let reported = reportedPrNumbers(ctx.session)
    var out: [RepoPull] = []
    var notFound: [String] = []
    for r in repos {
        guard let n = reported[r.lowercased()]?.max() else { continue }
        if let pr = try await pulls.get(r, n) { out.append(RepoPull(repo: r, pr: pr)) } else { notFound.append("PR #\(n) not found in \(r)") }
    }
    if !notFound.isEmpty { return .failure(Message(message: notFound.joined(separator: "; "))) }
    if out.isEmpty {
        return .failure(Message(message: "no pull request for \(repos.joined(separator: ", ")) reported by the Devin session yet"))
    }
    return .success(out)
}

/// PR numbers reported on the session, keyed by lower-cased `owner/repo`.
private func reportedPrNumbers(_ session: DevinSession?) -> [String: [Int]] {
    var map: [String: [Int]] = [:]
    for p in parsePrUrls(session?.pullRequests.map(\.prUrl) ?? []) {
        map[p.repo.lowercased(), default: []].append(p.number)
    }
    return map
}

/// Stable per target + session + purpose, as OpenCode Go expects for `x-opencode-session`.
public func conversationId(target: String, session: String?, purpose: String) -> String {
    "aikicker-\(target)-\(session ?? "nosession")-\(purpose)"
}

private func buildEvidence(_ ctx: CheckContext, _ deps: CheckDeps, _ pulls: PullCache, _ results: [CheckResult]) async throws -> String {
    var parts = ["Repositories in scope: \(ctx.target.repos.joined(separator: ", "))"]
    if !results.isEmpty {
        parts.append("Automated checks:\n" + results.map { "- [\($0.passed == true ? "PASS" : "FAIL")] \($0.label): \($0.detail)" }.joined(separator: "\n"))
    }
    if let s = ctx.session {
        parts.append("Devin session status: \(s.status)/\(s.statusDetail ?? "-")")
        if let so = s.structuredOutput, so != .null { parts.append("Devin structured output:\n\(so.prettyText)") }
    }
    switch try await resolvePrs(nil, nil, ctx, pulls) {
    case .failure(let m):
        parts.append("Pull requests: \(m.message)")
    case .success(let resolved):
        for rp in resolved {
            let ref = "\(rp.repo)#\(rp.pr.number)"
            parts.append("Pull request \(ref) (\(rp.pr.merged ? "merged" : rp.pr.state)) \(rp.pr.htmlUrl)\nTitle: \(rp.pr.title)\nBase: \(rp.pr.base.ref)\n\n\(rp.pr.body ?? "")")
            let files = try await deps.github.listPullFiles(rp.repo, rp.pr.number)
            parts.append("Changed files in \(ref):\n" + files.map { "- \($0.status) \($0.filename) (+\($0.additions)/-\($0.deletions))" }.joined(separator: "\n"))
            parts.append("Diff of \(ref):\n" + files.map { "--- \($0.filename)\n\($0.patch ?? "(binary or too large)")" }.joined(separator: "\n\n"))
        }
    }
    let known = Set(ctx.target.repos.map { $0.lowercased() })
    let outside = parsePrUrls(ctx.session?.pullRequests.map(\.prUrl) ?? []).filter { !known.contains($0.repo.lowercased()) }
    if !outside.isEmpty {
        parts.append("The session also reported PRs in repositories outside the target's scope (not evaluated): " + outside.map { "\($0.repo)#\($0.number)" }.joined(separator: ", "))
    }
    let recent = ctx.messages.suffix(20)
    if !recent.isEmpty {
        parts.append("Recent session messages:\n" + recent.map { "[\($0.source)] \($0.message)" }.joined(separator: "\n\n"))
    }
    let text = parts.joined(separator: "\n\n")
    if text.count <= maxEvidenceChars { return text }
    return "\(text.prefix(maxEvidenceChars))\n\n[evidence truncated: \(text.count - maxEvidenceChars) more characters omitted]"
}

public func formatResults(_ results: [CheckResult]) -> String {
    results.map { "- [\($0.passed == nil ? "SKIP" : $0.passed! ? "PASS" : "FAIL")] \($0.label): \($0.detail)" }.joined(separator: "\n")
}
