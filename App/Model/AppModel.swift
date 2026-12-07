import AikickerCore
import AppKit
import Foundation
import Observation
import ServiceManagement
import UserNotifications

struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let date: Date
    let text: String
    var target: String? {
        guard text.hasPrefix("["), let end = text.firstIndex(of: "]") else { return nil }
        return String(text[text.index(after: text.startIndex)..<end])
    }
    var isError: Bool { text.contains(" error: ") || text.hasPrefix("ERROR") || text.contains("failed") }
}

/// A target as shown in the app: its configuration (if any), latest outcome and state.
struct TargetRow: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var configured: Bool
    var discovered: Bool
    var enabled: Bool
    var outcome: TargetOutcome?
    var state: TargetState?
    /// The policy from the saved settings (so edits show up before the next check).
    var policy: Policy?

    var needsAttention: Bool { state?.escalation != nil || outcome?.action == .escalate || outcome?.action == .error }
}

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case overview, watchList, settings, transfer, activity
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: "モニター"
        case .watchList: "監視対象"
        case .settings: "設定"
        case .transfer: "移行"
        case .activity: "アクティビティ"
        }
    }
    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .watchList: "scope"
        case .settings: "gearshape"
        case .transfer: "arrow.left.arrow.right.square"
        case .activity: "list.bullet.rectangle"
        }
    }
}

@MainActor @Observable
final class AppModel {
    // MARK: Persisted settings (drafts are what the editors change; saved = what the watcher uses)
    var config = AikickerConfig()
    private(set) var savedConfig = AikickerConfig()
    var secrets: [String: String] = [:]
    private(set) var savedSecrets: [String: String] = [:]
    var prefs = AppPreferences() {
        didSet { if prefs != oldValue { savePreferences(); if prefs.intervalMinutes != oldValue.intervalMinutes { rescheduleIfWatching() } } }
    }
    private(set) var state = EngineState()
    private(set) var hasConfigFile = false

    // MARK: Runtime
    var selection: SidebarItem? = .overview
    private(set) var outcomes: [String: TargetOutcome] = [:]
    private(set) var outcomeOrder: [String] = []
    private(set) var isWatching = false
    private(set) var isTicking = false
    private(set) var lastTickAt: Date?
    private(set) var nextTickAt: Date?
    private(set) var lastTickProblem: String?
    private(set) var logs: [LogEntry] = []
    private(set) var sessions: [DevinSession] = []
    private(set) var sessionsError: String?
    private(set) var isLoadingSessions = false
    var banner: Banner?

    struct Banner: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var isError = false
    }

    private var watchTask: Task<Void, Never>?
    private var lastTickStartedAt: Date?
    private var pendingStateEdits: [(inout EngineState) -> Void] = []
    private var githubTokenCache: String??
    private let logFile = LogFile(url: AppPaths.log)

    init() {
        AppPaths.ensureDirectory()
        load()
        logFile.trimIfNeeded()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.log("system woke up; the next tick runs if it is due") }
        }
        if prefs.watchOnLaunch && hasConfigFile && savedProblems.isEmpty { startWatching() }
    }

    // MARK: Derived

    var hasUnsavedChanges: Bool { config != savedConfig || secrets != savedSecrets }
    var orgIdFallback: String? { savedSecrets[SecretKey.devinOrgId.rawValue] }

    /// Problems in the draft (what is being edited).
    var draftProblems: [String] {
        var p = config.problems(orgIdFallback: secrets[SecretKey.devinOrgId.rawValue])
        p += Self.secretProblems(config, secrets)
        return p
    }

    /// Problems in the saved settings (what the watcher runs with).
    var savedProblems: [String] {
        savedConfig.problems(orgIdFallback: orgIdFallback) + Self.secretProblems(savedConfig, savedSecrets)
    }

    static func secretProblems(_ c: AikickerConfig, _ s: [String: String]) -> [String] {
        var out: [String] = []
        if s[SecretKey.devinApiKey.rawValue].nonEmpty == nil { out.append("Devin API キー（DEVIN_API_KEY）が未設定です") }
        if c.notify.discord != nil && s[SecretKey.discordBotToken.rawValue].nonEmpty == nil {
            out.append("Discord 通知を使うには Discord Bot トークン（DISCORD_BOT_TOKEN）が必要です")
        }
        return out
    }

    var resolvedSaved: ResolvedConfig? { try? savedConfig.resolve(orgIdFallback: orgIdFallback) }

    /// Configured targets first (config order), then discovered ones (as last seen).
    var rows: [TargetRow] {
        var out: [TargetRow] = []
        var seen = Set<String>()
        let resolved = resolvedSaved
        for t in savedConfig.targets where !t.name.isEmpty {
            seen.insert(t.name)
            out.append(TargetRow(name: t.name, configured: true, discovered: false, enabled: t.enabled, outcome: outcomes[t.name],
                                 state: state.targets[t.name], policy: resolved?.targets.first { $0.name == t.name }?.policy))
        }
        for name in outcomeOrder where !seen.contains(name) && name != "discover" {
            guard let o = outcomes[name], o.discovered else { continue }
            seen.insert(name)
            let rule = resolved?.discover.first { matchesRule($0, title: o.session?.title, repos: o.repos) }
            out.append(TargetRow(name: name, configured: false, discovered: true, enabled: true, outcome: o,
                                 state: state.targets[name], policy: rule?.policy ?? o.policy))
        }
        return out
    }

    var discoveryError: String? {
        guard let o = outcomes["discover"], o.action == .error else { return nil }
        return o.reason
    }

    // MARK: Load / save

    private func load() {
        if let text = try? String(contentsOf: AppPaths.config, encoding: .utf8) {
            hasConfigFile = true
            do {
                savedConfig = try SettingsIO.decodeConfig(yaml: text)
            } catch {
                banner = Banner(text: "設定ファイルを読み込めませんでした: \(error.localizedDescription)", isError: true)
            }
        }
        config = savedConfig
        savedSecrets = SecretsStore.load()
        secrets = savedSecrets
        if let data = try? Data(contentsOf: AppPaths.preferences), let p = try? JSONDecoder().decode(AppPreferences.self, from: data) {
            prefs = p
        }
        do {
            state = try EngineState.load(from: AppPaths.state)
        } catch {
            banner = Banner(text: "状態ファイルが壊れているため初期化しました: \(error.localizedDescription)", isError: true)
        }
    }

    /// Save the drafts (configuration + secrets). Invalid settings are saved too, but the watcher will not run them.
    func save() {
        do {
            AppPaths.ensureDirectory()
            try SettingsIO.configYAML(config).write(to: AppPaths.config, atomically: true, encoding: .utf8)
            if secrets != savedSecrets { try SecretsStore.save(secrets) }
            savedConfig = config
            savedSecrets = secrets.filter { !$0.value.isEmpty }
            secrets = savedSecrets
            hasConfigFile = true
            githubTokenCache = nil
            let problems = savedProblems
            banner = Banner(text: problems.isEmpty ? "設定を保存しました" : "保存しました（問題が \(problems.count) 件あるため監視は実行されません）", isError: !problems.isEmpty)
            log("settings saved")
        } catch {
            banner = Banner(text: "保存できませんでした: \(error.localizedDescription)", isError: true)
        }
    }

    func revert() {
        config = savedConfig
        secrets = savedSecrets
    }

    private func savePreferences() {
        AppPaths.ensureDirectory()
        if let data = try? JSONEncoder().encode(prefs) { try? data.write(to: AppPaths.preferences, options: .atomic) }
    }

    private func saveState() {
        do { try state.save(to: AppPaths.state) } catch { log("ERROR saving state: \(error.localizedDescription)") }
    }

    // MARK: Import / export

    /// Read an export file.
    func readImport(_ url: URL) throws -> SettingsBundle {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let text = try String(contentsOf: url, encoding: .utf8)
        do { return try SettingsIO.parseImport(text) } catch { throw ImportError(file: url.lastPathComponent, underlying: error) }
    }

    struct ImportError: LocalizedError {
        let file: String
        let underlying: Error
        var errorDescription: String? { "\(file): \(underlying.localizedDescription)" }
    }

    /// Apply an import: every section present in the file replaces what this Mac has. Saved immediately.
    func applyImport(_ bundle: SettingsBundle) {
        if let c = bundle.config { config = c }
        if !bundle.secrets.isEmpty { secrets = bundle.secrets.filter { !$0.value.isEmpty } }
        if let a = bundle.app { prefs = a }
        if let st = bundle.state {
            outcomes = [:]
            outcomeOrder = []
            editState { $0 = st }
        }
        save()
        hasConfigFile = true
        log("imported: \(bundle.config == nil ? "no settings" : "settings"), \(bundle.secrets.count) key(s)\(bundle.app == nil ? "" : ", preferences")\(bundle.state.map { ", state of \($0.targets.count) target(s)" } ?? "")")
        banner = Banner(text: "インポートしました")
    }

    /// Everything on this Mac (saved settings, API keys, preferences, state) as one YAML file.
    func exportText() throws -> String {
        try SettingsIO.exportYAML(SettingsBundle(config: savedConfig, secrets: savedSecrets, app: prefs, state: state))
    }

    // MARK: Watching

    func startWatching() {
        guard !isWatching else { return }
        isWatching = true
        log("watching every \(formatMinutes(prefs.intervalMinutes))\(prefs.dryRun ? " (dry-run)" : "")")
        scheduleLoop(runNow: true)
    }

    func stopWatching() {
        guard isWatching else { return }
        isWatching = false
        watchTask?.cancel()
        watchTask = nil
        nextTickAt = nil
        log(isTicking ? "stopping after the current tick" : "stopped")
    }

    /// A new interval counts from the start of the last check (or now), like the regular schedule.
    private func rescheduleIfWatching() {
        guard isWatching else { return }
        watchTask?.cancel()
        nextTickAt = max((lastTickStartedAt ?? Date()).addingTimeInterval(prefs.intervalMinutes * 60), Date())
        if let next = nextTickAt { log("check interval changed to \(formatMinutes(prefs.intervalMinutes)); next tick at \(next.formatted(date: .omitted, time: .standard))") }
        scheduleLoop(runNow: false)
    }

    private func scheduleLoop(runNow: Bool) {
        watchTask = Task { [weak self] in
            var first = runNow
            while !Task.isCancelled {
                guard let self else { return }
                if first || self.nextTickAt.map({ Date() >= $0 }) ?? true {
                    first = false
                    let started = Date()
                    self.lastTickStartedAt = started
                    // Run the tick in its own task so stopping never interrupts it halfway.
                    await Task { await self.tick() }.value
                    self.nextTickAt = max(started.addingTimeInterval(self.prefs.intervalMinutes * 60), Date())
                    if self.isWatching, let next = self.nextTickAt { self.log("next tick at \(next.formatted(date: .omitted, time: .standard))") }
                }
                // Short slices follow the wall clock, so a Mac that slept through the deadline ticks right after waking.
                try? await Task.sleep(for: .seconds(min(15, max(1, (self.nextTickAt ?? Date()).timeIntervalSinceNow))))
            }
        }
    }

    /// Run one tick now (all targets, or only the given ones).
    func runNow(only: Set<String>? = nil) {
        Task { await tick(only: only) }
    }

    private func tick(only: Set<String>? = nil) async {
        guard !isTicking else { return }
        let problems = savedProblems
        guard problems.isEmpty, let resolved = resolvedSaved else {
            lastTickProblem = problems.first ?? "設定に問題があります"
            log("ERROR: not running: \(problems.joined(separator: "; "))")
            return
        }
        isTicking = true
        defer { isTicking = false }
        lastTickProblem = nil
        let dry = prefs.dryRun
        log("--- tick\(only.map { " (\($0.sorted().joined(separator: ", ")))" } ?? "")\(dry ? " (dry-run)" : "") ---")
        let deps = await makeDeps(resolved)
        var working = state
        let results = await runOnce(resolved, state: &working, deps: deps, options: RunOptions(dryRun: dry, only: only))
        if !dry {
            for edit in pendingStateEdits { edit(&working) }
            state = working
            saveState()
        }
        pendingStateEdits = []
        if only == nil {
            outcomes = [:]
            outcomeOrder = []
        }
        for o in results {
            if outcomes[o.target] == nil { outcomeOrder.append(o.target) }
            outcomes[o.target] = o
        }
        lastTickAt = Date()
        let errors = results.filter { $0.action == .error }.count
        log("tick done: \(results.count) target(s)\(errors > 0 ? ", \(errors) error(s)" : "")")
    }

    private func makeDeps(_ resolved: ResolvedConfig) async -> EngineDeps {
        let secrets = savedSecrets
        let devin = DevinClient(baseUrl: resolved.devinBaseUrl, orgId: resolved.orgId, apiKey: secrets[SecretKey.devinApiKey.rawValue] ?? "")
        let github = GitHubClient(token: await githubToken())
        let llm = OpenCodeGoLLM(apiKey: secrets[SecretKey.opencodeApiKey.rawValue], settings: resolved.llm)
        let logSink: @Sendable (String) -> Void = { [weak self] line in Task { @MainActor in self?.log(line) } }
        let onEvent: @Sendable (LocalEvent) -> Void = { [weak self] e in Task { @MainActor in self?.notify(e) } }
        let notifier: any Notifier
        if let discord = resolved.discord, let token = secrets[SecretKey.discordBotToken.rawValue].nonEmpty {
            notifier = TeeNotifier(primary: DiscordNotifier(token: token, settings: discord), onEvent: onEvent)
        } else {
            notifier = LocalNotifier(log: logSink, onEvent: onEvent)
        }
        return EngineDeps(devin: devin, github: github, llm: llm, notifier: notifier, log: logSink)
    }

    /// GITHUB_TOKEN, else the token of a logged-in GitHub CLI (`gh auth token`).
    private func githubToken() async -> String? {
        if let t = savedSecrets[SecretKey.githubToken.rawValue].nonEmpty { return t }
        if let cached = githubTokenCache { return cached }
        let res = await ShellCommandRunner().run("gh auth token", cwd: nil, timeout: 20)
        let token = res.exitCode == 0 ? res.output.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty : nil
        githubTokenCache = .some(token)
        log(token != nil ? "GITHUB_TOKEN is not set; using the GitHub CLI token (gh auth token)"
                         : "WARNING: no GitHub token; only public repositories can be read (60 requests/hour)")
        return token
    }

    // MARK: Sessions (for the discover preview and the session picker)

    func refreshSessions() async {
        guard let key = (secrets[SecretKey.devinApiKey.rawValue] ?? savedSecrets[SecretKey.devinApiKey.rawValue]).nonEmpty,
              let org = config.devin.orgId.nonEmpty ?? secrets[SecretKey.devinOrgId.rawValue].nonEmpty else {
            sessionsError = "Devin の API キーと Organization ID を設定してください"
            return
        }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            sessions = try await DevinClient(baseUrl: config.devin.baseUrl, orgId: org, apiKey: key).listSessions()
            sessionsError = nil
        } catch {
            sessionsError = error.localizedDescription
        }
    }

    // MARK: Per-target actions

    /// Edit the engine state now; if a tick is running, the edit is re-applied to its result.
    func editState(_ edit: @escaping (inout EngineState) -> Void) {
        edit(&state)
        if isTicking { pendingStateEdits.append(edit) }
        saveState()
    }

    func setPaused(_ name: String, _ paused: Bool) {
        editState { $0.targets[name, default: TargetState()].paused = paused }
        log("[\(name)] \(paused ? "paused" : "resumed") from the app")
    }

    func markDone(_ name: String) {
        let now = Date().isoString
        let hash = resolvedSaved?.targets.first { $0.name == name }.map(targetHash)
        editState {
            $0.targets[name, default: TargetState()].doneAt = now
            $0.targets[name, default: TargetState()].doneBy = .human
            $0.targets[name, default: TargetState()].goalHash = hash
            $0.targets[name, default: TargetState()].escalation = nil
        }
        log("[\(name)] marked done from the app")
    }

    func reopen(_ name: String) {
        editState {
            $0.targets[name]?.doneAt = nil
            $0.targets[name]?.doneBy = nil
            $0.targets[name]?.goalHash = nil
        }
        log("[\(name)] watching again (from the app)")
    }

    func resolveEscalation(_ name: String) {
        editState {
            $0.targets[name]?.escalation = nil
            $0.targets[name]?.kicks = 0
        }
        log("[\(name)] escalation closed from the app")
    }

    func resetState(_ name: String) {
        editState { $0.targets[name] = nil }
        log("[\(name)] state reset from the app")
    }

    /// Send a message to a session as the human supervisor.
    func sendMessage(sessionId: String, target: String, text: String) async -> Bool {
        guard let resolved = resolvedSaved, let key = savedSecrets[SecretKey.devinApiKey.rawValue].nonEmpty else {
            banner = Banner(text: "Devin の設定を先に保存してください", isError: true)
            return false
        }
        do {
            try await DevinClient(baseUrl: resolved.devinBaseUrl, orgId: resolved.orgId, apiKey: key).sendMessage(sessionId, text)
            log("[\(target)] message sent from the app")
            editState { $0.targets[target]?.kicks = 0 }
            banner = Banner(text: "Devin にメッセージを送りました")
            return true
        } catch {
            banner = Banner(text: "送信できませんでした: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    // MARK: Logging and notifications

    func log(_ text: String) {
        let entry = LogEntry(date: Date(), text: text)
        logs.append(entry)
        if logs.count > 3000 { logs.removeFirst(logs.count - 3000) }
        logFile.append("\(entry.date.formatted(.iso8601.dateSeparator(.dash).timeSeparator(.colon))) \(text)")
    }

    func clearLogs() { logs.removeAll() }

    private func notify(_ event: LocalEvent) {
        guard prefs.systemNotifications else { return }
        let content = UNMutableNotificationContent()
        switch event {
        case .escalation(let n):
            content.title = "aikicker: \(n.target) に対応が必要です"
            content.body = "\(n.reason)\n\(n.question)"
            content.sound = .default
        case .announcement(let text):
            content.title = "aikicker"
            content.body = text.replacingOccurrences(of: "`", with: "")
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                banner = Banner(text: "ログイン時の起動を変更できません: \(error.localizedDescription)", isError: true)
            }
        }
    }
}

func formatMinutes(_ m: Double) -> String {
    if m >= 60, m.truncatingRemainder(dividingBy: 60) == 0 { return "\(Int(m / 60))時間" }
    return m == m.rounded() ? "\(Int(m))分" : String(format: "%.1f分", m)
}
