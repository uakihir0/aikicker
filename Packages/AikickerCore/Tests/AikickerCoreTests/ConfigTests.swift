import Foundation
import Testing
@testable import AikickerCore

@Suite struct ConfigTests {
    @Test func appliesDefaultsAndDefaultTags() throws {
        let cfg = try config("""
        version: 1
        targets:
          - name: a
            repo: o/r
            goal: { description: x }
        """, orgId: "org-env")
        #expect(cfg.orgId == "org-env")
        #expect(cfg.llm.model == "deepseek-v4.1-flash")
        let t = try #require(cfg.targets.first)
        #expect(t.devin.tags == ["aikicker:a"])
        #expect(t.policy.maxKicks == 5)
        #expect(t.policy.onSessionEnded == .escalate)
    }

    @Test func layersPolicyOverrides() throws {
        let cfg = try config("""
        version: 1
        defaults: { policy: { maxKicks: 2, stallMinutes: 10 } }
        targets:
          - { name: a, repo: o/r, policy: { maxKicks: 7 } }
        """)
        #expect(cfg.targets[0].policy.maxKicks == 7)
        #expect(cfg.targets[0].policy.stallMinutes == 10)
    }

    @Test func reportsEveryProblem() throws {
        let raw = try SettingsIO.decodeConfig(yaml: """
        version: 1
        targets:
          - { name: a, repo: bad }
          - { name: a, repo: o/r, policy: { onSessionEnded: create } }
          - name: b
            repos: [o/api, o/web]
            goal:
              checks:
                - { type: file, path: README.md }
                - { type: pr, number: 3 }
                - { type: ci, repo: o/other }
                - { type: file, repo: o/api, path: x, matches: "(" }
        discover:
          - {}
          - { titlePrefix: x, policy: { onSessionEnded: create } }
        """)
        let problems = raw.problems(orgIdFallback: nil)
        let text = problems.joined(separator: "\n")
        #expect(text.contains("Organization ID"))
        #expect(text.contains("owner/repo"))
        #expect(text.contains("重複"))
        #expect(text.contains("goal.description か devin.prompt"))
        #expect(text.contains("repo を指定してください"))
        #expect(text.contains("number を使うときは"))
        #expect(text.contains("o/other"))
        #expect(text.contains("正規表現"))
        #expect(text.contains("titlePrefix か repos"))
        #expect(text.contains("create は使えません"))
    }

    @Test func nothingToWatchIsAnError() throws {
        #expect(throws: ConfigError.self) { try config("version: 1") }
        #expect(try config("version: 1\ndiscover: [{ titlePrefix: \"[yolo]\" }]").targets.isEmpty)
    }

    @Test func repoAndReposAreMergedAndDeduplicated() throws {
        let cfg = try config("version: 1\ntargets: [{ name: a, repo: o/api, repos: [o/web, O/API] }]")
        #expect(cfg.targets[0].repos == ["o/api", "o/web"])
    }

    @Test func exampleConfigLoads() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../examples/aikicker.yaml").standardized
        let cfg = try config(String(contentsOf: url, encoding: .utf8))
        #expect(cfg.targets.map(\.name) == ["dark-mode", "flaky-tests", "checkout-v2"])
        #expect(cfg.targets[2].repos == ["acme/api", "acme/web"])
        #expect(cfg.discover.count == 1)
        #expect(cfg.discover[0].titlePrefix == "[yolo]")
        #expect(cfg.discover[0].policy.keepAlive)
        #expect(cfg.discord?.allowedUserIds == ["234567890123456789"])
    }
}

@Suite struct SettingsIOTests {
    let sample = """
    version: 1
    llm: { model: m1, effort: high }
    notify:
      discord: { channelId: "123456789012345678", allowedUserIds: ["234567890123456789"] }
    defaults: { policy: { keepAlive: true } }
    targets:
      - name: a
        repos: [o/api, o/web]
        goal:
          description: Ship it
          checks:
            - { type: pr, repo: o/api }
            - { type: ci, repo: o/web, required: [e2e] }
            - { type: session, criterion: done }
        devin: { sessionId: abc }
    discover:
      - { titlePrefix: "[yolo]", repos: [o/api] }
    """

    @Test func exportRoundTripsEverything() throws {
        let cfg = try SettingsIO.decodeConfig(yaml: sample)
        var app = AppPreferences()
        app.intervalMinutes = 5
        app.dryRun = true
        var ts = TargetState()
        ts.sessionId = "abc"
        ts.kicks = 2
        ts.lastKickAt = "2026-12-06T15:57:09.049Z"
        ts.verdicts = ["k": GoalVerdict(met: false, reason: "残作業: フェーズ 3")]
        ts.escalation = Escalation(reason: "needs approval", sessionId: "abc", openedAt: "2026-12-06T16:00:00.000Z", discordThreadId: "123")
        var state = EngineState()
        state.targets = ["a": ts]
        let bundle = SettingsBundle(config: cfg, secrets: ["DEVIN_API_KEY": "cog_x", "OPENCODE_API_KEY": "sk:1", "EMPTY": ""], app: app, state: state)
        let text = try SettingsIO.exportYAML(bundle)
        #expect(text.contains("Keep this file private"))
        let back = try SettingsIO.parseImport(text)
        #expect(back.config == cfg)
        #expect(back.secrets == ["DEVIN_API_KEY": "cog_x", "OPENCODE_API_KEY": "sk:1"])
        #expect(back.app == app)
        #expect(back.state == state)
        #expect(back.config?.notify.discord?.channelId == "123456789012345678")
        #expect(back.config?.targets[0].goal.checks.map(\.type) == [.pr, .ci, .session])
    }

    @Test func importsAFileWithOnlySomeSections() throws {
        let b = try SettingsIO.parseImport(sample)
        #expect(b.config?.targets.first?.name == "a")
        #expect(b.secrets.isEmpty)
        #expect(b.app == nil)
        #expect(b.state == nil)
        let keysOnly = try SettingsIO.parseImport("secrets:\n  DEVIN_API_KEY: cog_1\n")
        #expect(keysOnly.config == nil)
        #expect(keysOnly.secrets == ["DEVIN_API_KEY": "cog_1"])
    }

    @Test func rejectsUnrelatedFiles() {
        #expect(throws: SettingsIOError.self) { try SettingsIO.parseImport("just some text") }
        #expect(throws: SettingsIOError.self) { try SettingsIO.parseImport("DEVIN_API_KEY=cog_1") }
        #expect(throws: SettingsIOError.self) { try SettingsIO.parseImport("foo: bar") }
    }

    @Test func checkEncodingOnlyKeepsRelevantFields() throws {
        var c = Check(type: .command)
        c.run = "make test"
        c.path = "ignored"
        let yaml = try SettingsIO.configYAML({ var x = AikickerConfig(); x.targets = [TargetConfig(name: "a", repos: ["o/r"], goal: GoalConfig(checks: [c]))]; return x }())
        #expect(yaml.contains("run: make test"))
        #expect(!yaml.contains("ignored"))
        #expect(yaml.contains("repo: o/r"))
    }
}
