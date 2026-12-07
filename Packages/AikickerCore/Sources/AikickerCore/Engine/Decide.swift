import Foundation

public enum Decision: Equatable, Sendable {
    case done(reason: String)
    case wait(reason: String)
    /// `afterGoal`: the goal checks pass, but keepAlive wants the session to keep going.
    case kick(reason: String, afterGoal: Bool = false)
    /// Agent is waiting for user input: ask the LLM whether a human is really needed.
    case triage(reason: String)
    case escalate(reason: String, question: String)
    case create(reason: String)

    public var reason: String {
        switch self {
        case .done(let r), .wait(let r), .kick(let r, _), .triage(let r), .escalate(let r, _), .create(let r): r
        }
    }
}

public struct DecideInput: Sendable {
    public var goalMet: Bool
    public var session: DevinSession?
    /// Newest activity in the session (last message or update).
    public var lastActivity: Date?
    public var state: TargetState
    public var policy: Policy
    /// True when the session is pinned in config (aikicker must not replace it).
    public var sessionPinned: Bool
    public var now: Date
}

/// Suspension reasons that a message (kick) can resolve.
private let resumableSuspensions: Set<String> = ["inactivity", "error"]

/// Pure decision function: what should happen to a target on this tick.
public func decide(_ input: DecideInput) -> Decision {
    let policy = input.policy
    if input.goalMet {
        if !policy.keepAlive { return .done(reason: "goal met") }
        if let s = input.session, isResting(s) {
            return withLimits(input, .kick(
                reason: "the completion checks pass, but keepAlive: the session stopped (\(s.status)/\(s.statusDetail ?? "-"))",
                afterGoal: true
            ))
        }
        return .wait(reason: "the completion checks pass; keepAlive keeps watching")
    }

    guard let session = input.session else { return sessionGone(input, "no Devin session found for this target") }
    let detail = session.statusDetail ?? ""
    switch session.status {
    case "new", "claimed", "resuming":
        return .wait(reason: "session is starting (\(session.status))")
    case "exit", "error":
        return sessionGone(input, "session ended (\(session.status)\(detail.isEmpty ? "" : "/\(detail)")) but the goal is not met")
    case "suspended":
        if detail == "user_request" {
            if policy.keepAlive { return withLimits(input, .kick(reason: "session was put to sleep by a user, but keepAlive is on")) }
            return .wait(reason: "session was put to sleep by a user; leaving it alone")
        }
        if resumableSuspensions.contains(detail) || detail.isEmpty {
            return withLimits(input, .kick(reason: "session is suspended (\(detail.isEmpty ? "unknown reason" : detail)) but the goal is not met"))
        }
        return .escalate(
            reason: "session is suspended for a reason aikicker cannot fix: \(detail)",
            question: "Please resolve the account / quota issue, then reply `!resume` (or answer in Devin directly)."
        )
    case "running":
        switch detail {
        case "finished":
            return withLimits(input, .kick(reason: "Devin reports the task as finished but the goal is not met"))
        case "waiting_for_user":
            return withLimits(input, .triage(reason: "Devin is waiting for user input"))
        case "waiting_for_approval":
            return .escalate(
                reason: "Devin is waiting for an action approval (safe mode)",
                question: "Please review and approve or reject the pending action in the Devin session."
            )
        default:
            let idle = input.lastActivity.map { input.now.timeIntervalSince($0) } ?? 0
            if idle >= policy.stallMinutes * 60 {
                return withLimits(input, .kick(reason: "no activity for \(Int((idle / 60).rounded())) minutes while working"))
            }
            return .wait(reason: "Devin is working")
        }
    default:
        return .wait(reason: "unknown session status \(session.status)")
    }
}

private func sessionGone(_ input: DecideInput, _ reason: String) -> Decision {
    let policy = input.policy
    if policy.onSessionEnded == .create && !input.sessionPinned {
        if input.state.sessionsCreated >= policy.maxSessions {
            return .escalate(
                reason: "\(reason); already created \(input.state.sessionsCreated) session(s) (maxSessions=\(policy.maxSessions))",
                question: "Should the task continue? Start a new session manually or adjust the goal, then reply `!resume`."
            )
        }
        return .create(reason: reason)
    }
    return .escalate(
        reason: reason,
        question: "Should the task continue? Start or resume a session in Devin, or reply `!done` if the goal no longer applies."
    )
}

/// Apply kick limits and cooldown to a kick/triage decision.
private func withLimits(_ input: DecideInput, _ d: Decision) -> Decision {
    let state = input.state, policy = input.policy
    if state.kicks >= policy.maxKicks && !policy.keepAlive {
        return .escalate(
            reason: "\(d.reason); already kicked \(state.kicks) time(s) without reaching the goal (maxKicks=\(policy.maxKicks))",
            question: "Devin does not seem to make progress on its own. Please give it guidance in this thread or in the session."
        )
    }
    if let last = state.lastKickAt.flatMap(Date.init(iso:)) {
        let since = input.now.timeIntervalSince(last)
        if since < policy.kickCooldownMinutes * 60 {
            return .wait(reason: "\(d.reason); last kick \(Int((since / 60).rounded())) min ago (cooldown)")
        }
    }
    return d
}

/// Stopped in a way a message can resume (not working, not ended, not blocked on billing/approval).
func isResting(_ s: DevinSession) -> Bool {
    let detail = s.statusDetail ?? ""
    if s.status == "running" { return detail == "finished" || detail == "waiting_for_user" }
    if s.status == "suspended" { return detail.isEmpty || detail == "user_request" || resumableSuspensions.contains(detail) }
    return false
}

/// Newest activity timestamp for a session.
public func lastActivity(_ session: DevinSession, _ messages: [DevinMessage]) -> Date {
    max(session.updatedDate, messages.last?.date ?? .distantPast)
}
