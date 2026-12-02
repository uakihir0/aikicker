import type { Policy } from "../config.ts";
import type { DevinSession } from "../devin/client.ts";
import { toEpochMs } from "../devin/client.ts";
import type { TargetState } from "../state.ts";

export type Decision =
  | { kind: "done"; reason: string }
  | { kind: "wait"; reason: string }
  /** `afterGoal`: the goal checks pass, but keepAlive wants the session to keep going. */
  | { kind: "kick"; reason: string; afterGoal?: boolean }
  /** Agent is waiting for user input: ask the LLM whether a human is really needed. */
  | { kind: "triage"; reason: string }
  | { kind: "escalate"; reason: string; question: string }
  | { kind: "create"; reason: string };

export interface DecideInput {
  goalMet: boolean;
  session: DevinSession | null;
  /** Newest activity in the session (last message or update), epoch ms. */
  lastActivityMs: number | null;
  state: TargetState;
  policy: Policy;
  /** True when the session is pinned in config (aikicker must not replace it). */
  sessionPinned: boolean;
  now: number;
}

const MINUTE = 60_000;

/** Suspension reasons that a message (kick) can resolve. */
const RESUMABLE_SUSPENSIONS = new Set(["inactivity", "error"]);

/**
 * Pure decision function: what should happen to a target on this tick.
 * Escalation bookkeeping (open threads, human replies) is handled by the
 * runner before this is called.
 */
export function decide(input: DecideInput): Decision {
  const { session, state, policy, now } = input;

  if (input.goalMet) {
    if (!policy.keepAlive) return { kind: "done", reason: "goal met" };
    if (session && isResting(session)) {
      return withLimits(input, {
        kind: "kick",
        reason: `the completion checks pass, but keepAlive: the session stopped (${session.status}/${session.status_detail ?? "-"})`,
        afterGoal: true,
      });
    }
    return { kind: "wait", reason: "the completion checks pass; keepAlive keeps watching" };
  }

  if (!session) {
    return sessionGone(input, "no Devin session found for this target");
  }

  const detail = session.status_detail ?? "";
  switch (session.status) {
    case "new":
    case "claimed":
    case "resuming":
      return { kind: "wait", reason: `session is starting (${session.status})` };

    case "exit":
    case "error":
      return sessionGone(input, `session ended (${session.status}${detail ? `/${detail}` : ""}) but the goal is not met`);

    case "suspended":
      if (detail === "user_request") {
        if (policy.keepAlive) return kickOrHold(input, "session was put to sleep by a user, but keepAlive is on");
        return { kind: "wait", reason: "session was put to sleep by a user; leaving it alone" };
      }
      if (RESUMABLE_SUSPENSIONS.has(detail) || detail === "") {
        return kickOrHold(input, `session is suspended (${detail || "unknown reason"}) but the goal is not met`);
      }
      return {
        kind: "escalate",
        reason: `session is suspended for a reason aikicker cannot fix: ${detail}`,
        question: "Please resolve the account / quota issue, then reply `!resume` (or answer in Devin directly).",
      };

    case "running":
      switch (detail) {
        case "finished":
          return kickOrHold(input, "Devin reports the task as finished but the goal is not met");
        case "waiting_for_user":
          return withLimits(input, { kind: "triage", reason: "Devin is waiting for user input" });
        case "waiting_for_approval":
          return {
            kind: "escalate",
            reason: "Devin is waiting for an action approval (safe mode)",
            question: "Please review and approve or reject the pending action in the Devin session.",
          };
        default: {
          const idleMs = input.lastActivityMs === null ? 0 : now - input.lastActivityMs;
          if (idleMs >= policy.stallMinutes * MINUTE) {
            return kickOrHold(input, `no activity for ${Math.round(idleMs / MINUTE)} minutes while working`);
          }
          return { kind: "wait", reason: "Devin is working" };
        }
      }

    default:
      return { kind: "wait", reason: `unknown session status ${session.status}` };
  }

  function sessionGone(i: DecideInput, reason: string): Decision {
    if (policy.onSessionEnded === "create" && !i.sessionPinned) {
      if (state.sessionsCreated >= policy.maxSessions) {
        return {
          kind: "escalate",
          reason: `${reason}; already created ${state.sessionsCreated} session(s) (maxSessions=${policy.maxSessions})`,
          question: "Should the task continue? Start a new session manually or adjust the goal, then reply `!resume`.",
        };
      }
      return { kind: "create", reason };
    }
    return {
      kind: "escalate",
      reason,
      question: "Should the task continue? Start or resume a session in Devin, or reply `!done` if the goal no longer applies.",
    };
  }
}

function kickOrHold(input: DecideInput, reason: string): Decision {
  return withLimits(input, { kind: "kick", reason });
}

/** Apply kick limits and cooldown to a kick/triage decision. */
function withLimits(input: DecideInput, d: Decision & { kind: "kick" | "triage" }): Decision {
  const { state, policy, now } = input;
  if (state.kicks >= policy.maxKicks && !policy.keepAlive) {
    return {
      kind: "escalate",
      reason: `${d.reason}; already kicked ${state.kicks} time(s) without reaching the goal (maxKicks=${policy.maxKicks})`,
      question: "Devin does not seem to make progress on its own. Please give it guidance in this thread or in the session.",
    };
  }
  if (state.lastKickAt) {
    const since = now - Date.parse(state.lastKickAt);
    if (since < policy.kickCooldownMinutes * MINUTE) {
      return { kind: "wait", reason: `${d.reason}; last kick ${Math.round(since / MINUTE)} min ago (cooldown)` };
    }
  }
  return d;
}

/** Stopped in a way a message can resume (not working, not ended, not blocked on billing/approval). */
function isResting(s: DevinSession): boolean {
  const detail = s.status_detail ?? "";
  if (s.status === "running") return detail === "finished" || detail === "waiting_for_user";
  if (s.status === "suspended") return detail === "" || detail === "user_request" || RESUMABLE_SUSPENSIONS.has(detail);
  return false;
}

/** Newest activity timestamp for a session, epoch ms. */
export function lastActivity(session: DevinSession, messages: { created_at: number }[]): number {
  const lastMsg = messages.length > 0 ? toEpochMs(messages[messages.length - 1]!.created_at) : 0;
  return Math.max(toEpochMs(session.updated_at), lastMsg);
}
