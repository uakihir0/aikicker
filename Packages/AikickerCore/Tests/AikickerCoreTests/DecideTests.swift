import Foundation
import Testing
@testable import AikickerCore

private func input(_ s: DevinSession?, goalMet: Bool = false, state: TargetState = TargetState(), policy: Policy = Policy(),
                   lastActivity: Date? = nil, pinned: Bool = false) -> DecideInput {
    DecideInput(goalMet: goalMet, session: s, lastActivity: lastActivity ?? NOW, state: state, policy: policy, sessionPinned: pinned, now: NOW)
}

private func kind(_ d: Decision) -> String {
    switch d {
    case .done: "done"
    case .wait: "wait"
    case .kick: "kick"
    case .triage: "triage"
    case .escalate: "escalate"
    case .create: "create"
    }
}

@Suite struct DecideTests {
    @Test(arguments: [
        ("running", "working", "wait"),
        ("running", "finished", "kick"),
        ("running", "waiting_for_user", "triage"),
        ("running", "waiting_for_approval", "escalate"),
        ("suspended", "inactivity", "kick"),
        ("suspended", "user_request", "wait"),
        ("suspended", "out_of_credits", "escalate"),
        ("exit", "", "escalate"),
        ("new", "", "wait"),
    ])
    func statusTable(status: String, detail: String, expected: String) {
        #expect(kind(decide(input(session(status: status, detail: detail.isEmpty ? nil : detail)))) == expected)
    }

    @Test func stalledWorkingSessionIsKicked() {
        let d = decide(input(session(), lastActivity: NOW.addingTimeInterval(-61 * 60)))
        #expect(kind(d) == "kick")
        #expect(d.reason.contains("61 minutes"))
    }

    @Test func cooldownAndKickLimit() {
        var st = TargetState()
        st.lastKickAt = NOW.addingTimeInterval(-10 * 60).isoString
        #expect(kind(decide(input(session(detail: "finished"), state: st))) == "wait")
        st.lastKickAt = nil
        st.kicks = 5
        #expect(kind(decide(input(session(detail: "finished"), state: st))) == "escalate")
        var keep = Policy()
        keep.keepAlive = true
        #expect(kind(decide(input(session(detail: "finished"), state: st, policy: keep))) == "kick")
    }

    @Test func keepAliveWakesUserSuspendedAndGoalMetSessions() {
        var keep = Policy()
        keep.keepAlive = true
        #expect(kind(decide(input(session(status: "suspended", detail: "user_request"), policy: keep))) == "kick")
        let d = decide(input(session(detail: "finished"), goalMet: true, policy: keep))
        #expect(d == .kick(reason: d.reason, afterGoal: true))
        #expect(kind(decide(input(session(), goalMet: true, policy: keep))) == "wait")
        #expect(kind(decide(input(session(), goalMet: true))) == "done")
    }

    @Test func createWhenAllowed() {
        var p = Policy()
        p.onSessionEnded = .create
        #expect(kind(decide(input(nil, policy: p))) == "create")
        #expect(kind(decide(input(nil, policy: p, pinned: true))) == "escalate")
        var st = TargetState()
        st.sessionsCreated = 3
        #expect(kind(decide(input(nil, state: st, policy: p))) == "escalate")
    }
}
