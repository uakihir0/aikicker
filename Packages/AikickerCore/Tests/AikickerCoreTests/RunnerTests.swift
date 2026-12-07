import Foundation
import Testing
@testable import AikickerCore

private let yolo = """
version: 1
defaults: { policy: { keepAlive: true, stallMinutes: 60 } }
discover:
  - { titlePrefix: "[yolo]", repos: [acme/svai, acme/ovelo] }
"""

@Suite struct DiscoverTests {
    @Test func sessionReposComeFromPRURLs() {
        let s = session(prs: [pr("acme/web", 1), pr("acme/api", 2), pr("ACME/web", 3)])
        #expect(sessionRepos(s) == ["acme/api", "acme/web"])
    }

    @Test func matchesPrefixAndAnyRepo() throws {
        let cfg = try config(yolo)
        let sessions = [
            session("s1", title: "[yolo]svai1", created: 1, prs: [pr("acme/svai", 1), pr("acme/lunaplay", 2)]),
            session("s2", title: "[yolo]ovelo2", created: 2, prs: [pr("acme/ovelo", 1), pr("acme/apkrun", 2)]),
            session("s3", title: "[yolo]other", created: 3, prs: [pr("acme/other", 1)]),
            session("s4", title: "svai manual", created: 4, prs: [pr("acme/svai", 1)]),
            session("s5", title: "[YOLO]svai", created: 5, prs: [pr("acme/svai", 1)]),
            session("s6", title: "[yolo]fresh", created: 6),
            session("s7", title: "[yolo]old", created: 7, prs: [pr("acme/svai", 1)], archived: true),
        ]
        let targets = discoverTargets(cfg, sessions: sessions, state: EngineState())
        #expect(targets.map(\.name) == ["svai1", "ovelo2"])
        #expect(targets[0].repos == ["acme/lunaplay", "acme/svai"])
        #expect(targets[0].policy.keepAlive)
        #expect(targets[0].discovered)
    }

    @Test func namesAreStable() throws {
        var state = EngineState()
        var old = TargetState(); old.sessionId = "s1"; old.lastCheckedAt = "2026-11-01T00:00:00Z"
        var recent = TargetState(); recent.sessionId = "s1"; recent.lastCheckedAt = "2026-12-01T00:00:00Z"
        state.targets = ["old": old, "svai": recent]
        let cfg = try config(yolo + "\ntargets:\n  - { name: static, repo: acme/x }\n  - { name: p, repo: acme/svai, devin: { sessionId: s5 } }\n")
        let sessions = [
            session("s1", title: "[yolo]renamed", created: 1, prs: [pr("acme/svai", 1)]),
            session("s2-aaaaaaaaaa", title: "[yolo]dup", created: 2, prs: [pr("acme/svai", 1)]),
            session("s3-bbbbbbbbbb", title: "[yolo]dup", created: 3, prs: [pr("acme/ovelo", 1)]),
            session("s4", title: "[yolo]static", created: 4, prs: [pr("acme/svai", 1)]),
            session("s5", title: "[yolo]pinned", created: 5, prs: [pr("acme/svai", 1)]),
        ]
        #expect(discoverTargets(cfg, sessions: sessions, state: state).map(\.name) == ["svai", "dup", "dup-s3-bbbbb", "static-s4"])
    }
}

@Suite struct RunnerTests {
    @Test func kicksAStoppedDiscoveredSessionOnly() async throws {
        let devin = FakeDevin(nil)
        devin.all = [
            session("s1", status: "suspended", detail: "inactivity", title: "[yolo]svai1", prs: [pr("acme/svai", 1)]),
            session("s2", title: "[yolo]other", prs: [pr("acme/other", 1)]),
        ]
        devin.messages = [DevinMessage(eventId: "1", source: "devin", message: "pausing", createdAt: sec(NOW) - 7200)]
        let sink = LogSink()
        let llm = FakeLLM()
        var state = EngineState()
        let outcomes = await runOnce(try config(yolo), state: &state, deps: deps(devin, llm: llm, sink: sink))
        #expect(outcomes.map(\.target) == ["svai1"])
        #expect(outcomes[0].action == .kick)
        #expect(devin.sent.first?.id == "s1")
        #expect(devin.sent.first?.message.hasPrefix("[aikicker]") == true)
        #expect(devin.sent.first?.message.contains("phase 2 still pending") == true)
        #expect(state.targets["svai1"]?.sessionId == "s1")
        #expect(state.targets["svai1"]?.kicks == 1)
        #expect(sink.lines.contains { $0.contains("discovered 1 session(s): svai1") })
        // The session verdict is cached: the next tick does not call the LLM again.
        _ = await runOnce(try config(yolo), state: &state, deps: deps(devin, llm: llm, now: NOW.addingTimeInterval(3600)))
        #expect(llm.sessionCalls == 1)
    }

    @Test func discoveryFailureStillProcessesConfiguredTargets() async throws {
        let devin = FakeDevin(session("fixed"))
        devin.listError = TransportError(message: "boom")
        var state = EngineState()
        let cfg = try config(yolo + "\ntargets:\n  - { name: static, repo: acme/x, devin: { sessionId: fixed } }\n")
        let outcomes = await runOnce(cfg, state: &state, deps: deps(devin))
        #expect(outcomes.map(\.target) == ["discover", "static"])
        #expect(outcomes.map(\.action) == [.error, .wait])
    }

    @Test func dryRunDoesNotMessageDevin() async throws {
        let devin = FakeDevin(session(detail: "finished"))
        devin.messages = [DevinMessage(eventId: "1", source: "devin", message: "done?", createdAt: sec(NOW) - 600)]
        var state = EngineState()
        let cfg = try config("version: 1\ntargets: [{ name: t1, repo: acme/app }]")
        let outcomes = await runOnce(cfg, state: &state, deps: deps(devin), options: RunOptions(dryRun: true))
        #expect(outcomes[0].action == .kick)
        #expect(outcomes[0].dryRun)
        #expect(devin.sent.isEmpty)
    }

    @Test func escalatesAndForwardsHumanReplies() async throws {
        let devin = FakeDevin(session(status: "running", detail: "waiting_for_approval"))
        let notifier = FakeNotifier()
        var state = EngineState()
        let cfg = try config("version: 1\ntargets: [{ name: t1, repo: acme/app, goal: { checks: [{ type: pr }] } }]")
        var outcomes = await runOnce(cfg, state: &state, deps: deps(devin, notifier: notifier))
        #expect(outcomes[0].action == .escalate)
        #expect(state.targets["t1"]?.escalation?.discordThreadId == "thread-1")

        notifier.replies = [HumanReply(id: "200", authorId: "u", authorName: "Aki", content: "Approve it")]
        outcomes = await runOnce(cfg, state: &state, deps: deps(devin, notifier: notifier))
        #expect(outcomes[0].action == .forward)
        #expect(devin.sent.last?.message.contains("Aki: Approve it") == true)
        #expect(state.targets["t1"]?.escalation == nil)
    }

    @Test func prCheckWithMergedPRMeetsTheGoal() async throws {
        let devin = FakeDevin(session(detail: "finished", prs: [pr("acme/app", 7)]))
        let github = FakeGitHub()
        github.pulls["acme/app#7"] = PullRequest(number: 7, state: "closed", merged: true)
        let notifier = FakeNotifier()
        var state = EngineState()
        let cfg = try config("version: 1\ntargets: [{ name: t1, repo: acme/app, goal: { checks: [{ type: pr }] } }]")
        let outcomes = await runOnce(cfg, state: &state, deps: deps(devin, github: github, notifier: notifier))
        #expect(outcomes[0].action == .done)
        #expect(outcomes[0].checks.first?.detail == "acme/app#7 is merged")
        #expect(state.targets["t1"]?.doneBy == .goal)
        #expect(notifier.announcements.count == 1)
    }

    @Test func stateDecodesWithMissingFields() throws {
        let json = #"{"version":1,"targets":{"svai":{"sessionId":"7a34","kicks":1,"lastKickAt":"2026-12-06T15:57:09.049Z","sessionsCreated":0,"paused":false,"verdicts":{"k":{"met":true,"reason":"r"}}}}}"#
        let state = try JSONDecoder().decode(EngineState.self, from: Data(json.utf8))
        #expect(state.targets["svai"]?.kicks == 1)
        #expect(Date(iso: state.targets["svai"]!.lastKickAt!) != nil)
    }
}

@Suite struct ParsingTests {
    @Test func prURLs() {
        let parsed = parsePrUrls(["https://github.com/a/b/pull/3", "https://github.com/a/b/pull/3", "https://x.com/nope", "https://github.com/c/d/pull/10"])
        #expect(parsed.map { "\($0.repo)#\($0.number)" } == ["a/b#3", "c/d#10"])
    }

    @Test func jsonReplies() throws {
        let fenced = parseJSONReply("Sure:\n```json\n{\"met\": true, \"reason\": \"ok\"}\n```", as: GoalVerdict.self)
        #expect(try fenced.get() == GoalVerdict(met: true, reason: "ok"))
        let prose = parseJSONReply("Verdict {\"needs_human\": false, \"reason\": \"r\", \"question_for_human\": \"\", \"message_to_agent\": \"go\"} end", as: Triage.self)
        #expect(try prose.get().messageToAgent == "go")
        if case .success = parseJSONReply("{\"met\": 1}", as: GoalVerdict.self) { Issue.record("should fail") }
    }

    @Test func snowflakesCompareNumerically() {
        #expect(compareSnowflake("99", "100") < 0)
        #expect(compareSnowflake("200", "100") > 0)
    }

    @Test func transcriptKeepsTheFirstInstruction() {
        let msgs = (0..<5).map { DevinMessage(eventId: "\($0)", source: $0 == 0 ? "user" : "devin", message: "m\($0)", createdAt: Double($0)) }
        let t = formatTranscript(msgs, recent: 2)
        #expect(t.contains("[initial instructions]"))
        #expect(t.contains("[2 message(s) omitted]"))
        #expect(t.contains("m4"))
        #expect(!t.contains("m2\n"))
    }
}
