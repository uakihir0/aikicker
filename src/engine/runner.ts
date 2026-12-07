import { createHash } from "node:crypto";
import { type CheckDeps, type CheckResult, conversationId, evaluateGoal, formatResults, type GoalResult } from "../checks.ts";
import type { Config, Target } from "../config.ts";
import { discoverTargets } from "../discover.ts";
import { type DevinApi, type DevinMessage, type DevinSession, toEpochMs } from "../devin/client.ts";
import type { LlmApi } from "../llm/llm.ts";
import type { HumanReply, Notifier } from "../notify/notifier.ts";
import { emptyTargetState, type State, type TargetState } from "../state.ts";
import { type Decision, decide, lastActivity } from "./decide.ts";

export interface RunnerDeps extends CheckDeps {
  devin: DevinApi;
  llm: LlmApi;
  notifier: Notifier;
  log: (msg: string) => void;
  now?: () => number;
}

export interface RunOptions {
  dryRun?: boolean;
  /** Only process these target names. */
  only?: string[];
}

export type ActionKind = "skip" | Decision["kind"] | "forward" | "error";

export interface TargetOutcome {
  target: string;
  action: ActionKind;
  reason: string;
  sessionUrl: string | null;
  checks: CheckResult[];
}

/** Marker prefix on every message aikicker sends to Devin. */
export const KICK_PREFIX = "[aikicker]";
const TRANSCRIPT_FOR_TRIAGE = 30;

/** Run one monitoring tick over all targets. Mutates `state` in place. */
export async function runOnce(config: Config, state: State, deps: RunnerDeps, opts: RunOptions = {}): Promise<TargetOutcome[]> {
  const outcomes: TargetOutcome[] = [];
  const targets = [...config.targets];
  if (config.discover.length > 0) {
    try {
      const found = discoverTargets(config, await deps.devin.listSessions(), state);
      deps.log(`discovered ${found.length} session(s)${found.length ? `: ${found.map((t) => t.name).join(", ")}` : ""}`);
      targets.push(...found);
    } catch (err) {
      const reason = `session discovery failed: ${(err as Error).message}`;
      deps.log(`[discover] error: ${reason}`);
      outcomes.push({ target: "discover", action: "error", reason, sessionUrl: null, checks: [] });
    }
  }
  for (const target of targets) {
    if (opts.only && !opts.only.includes(target.name)) continue;
    const tstate = (state.targets[target.name] ??= emptyTargetState());
    let outcome: TargetOutcome;
    try {
      outcome = await processTarget(target, tstate, state, deps, opts);
    } catch (err) {
      outcome = {
        target: target.name,
        action: "error",
        reason: (err as Error).message,
        sessionUrl: null,
        checks: [],
      };
    }
    tstate.lastCheckedAt = new Date(nowOf(deps)).toISOString();
    tstate.lastSummary = `${outcome.action}: ${outcome.reason}`;
    deps.log(`[${target.name}] ${opts.dryRun ? "(dry-run) " : ""}${outcome.action}: ${outcome.reason}`);
    for (const c of outcome.checks) {
      deps.log(`[${target.name}]   ${c.passed === null ? "SKIP" : c.passed ? "PASS" : "FAIL"} ${c.label}: ${c.detail}`);
    }
    outcomes.push(outcome);
  }
  return outcomes;
}

async function processTarget(
  target: Target,
  ts: TargetState,
  all: State,
  deps: RunnerDeps,
  opts: RunOptions,
): Promise<TargetOutcome> {
  const now = nowOf(deps);
  const dry = Boolean(opts.dryRun);
  const out = (action: ActionKind, reason: string, session: DevinSession | null, checks: CheckResult[] = []) => ({
    target: target.name,
    action,
    reason,
    sessionUrl: session?.url ?? null,
    checks,
  });

  if (!target.enabled) return out("skip", "target disabled", null);

  const hash = targetHash(target);
  const rearm = (why: string) => {
    deps.log(`[${target.name}] ${why}; watching again`);
    ts.doneAt = undefined;
    ts.doneBy = undefined;
    ts.goalHash = undefined;
  };
  if (ts.doneAt) {
    if (ts.goalHash !== hash) rearm("the goal definition changed");
    else if (ts.doneBy === "human") return out("skip", `marked done by a human at ${ts.doneAt}`, null);
    else if (target.policy.keepAlive) rearm("keepAlive is on");
  }

  // 1. Resolve the session.
  const session = target.devin.sessionId
    ? await deps.devin.getSession(target.devin.sessionId)
    : await deps.devin.findLatestSession(target.devin.tags);
  if (session && session.session_id !== ts.sessionId) {
    ts.sessionId = session.session_id;
    ts.kicks = 0;
    ts.lastKickAt = undefined;
  }
  // Archived sessions are retired by a human: never wake them, not even with keepAlive.
  if (session?.is_archived) return out("skip", "session is archived", session);
  const messages = session ? await deps.devin.listMessages(session.session_id) : [];

  // A goal-met target comes back when the session moves on (new instructions or new work).
  if (ts.doneAt) {
    const doneMs = Date.parse(ts.doneAt);
    if (messages.some((m) => toEpochMs(m.created_at) > doneMs)) rearm("new session activity since the goal was met");
    else return out("skip", `goal already met at ${ts.doneAt}`, session);
  }

  // 2. Escalation in progress: process human replies first.
  let forwarded = false;
  if (ts.escalation) {
    const res = await handleEscalation(target, ts, session, hash, deps, dry, now);
    if (res === "done") return out("done", "marked as done by a human", session);
    forwarded = res === "forwarded";
    if (ts.escalation && !ts.paused && session && statusKey(session) !== ts.escalation.sessionStatusKey) {
      await closeEscalation(ts, deps, dry, "Session state changed; aikicker resumes monitoring.");
    }
  }
  if (ts.paused) return out("skip", "paused by a human", session);
  if (forwarded) return out("forward", "forwarded a human reply to Devin", session);

  // 3. Evaluate the goal.
  // Only verdicts used in this evaluation are kept, so the cache stays small.
  const used: TargetState["verdicts"] = {};
  const goal: GoalResult = await evaluateGoal(
    { target, session, messages },
    {
      ...deps,
      verdictCache: {
        get: (k) => {
          const v = ts.verdicts[k];
          if (v) used[k] = v;
          return v;
        },
        set: (k, v) => {
          used[k] = v;
        },
      },
    },
  );
  if (!dry) ts.verdicts = used;

  if (ts.escalation && !goal.met) {
    return out("wait", `waiting for a human: ${ts.escalation.reason}`, session, goal.results);
  }

  // A session can be shared by several targets (e.g. one session spanning
  // several repositories, split into per-repo targets). Do not pile up on it:
  // honor another target's open escalation and the newest kick from any target.
  const others = session ? otherTargetsOnSession(all, target.name, session.session_id) : [];
  if (!goal.met) {
    const escalatedBy = others.find(([, s]) => s.escalation);
    if (escalatedBy) {
      return out("wait", `target ${escalatedBy[0]} is already waiting for a human on this session`, session, goal.results);
    }
  }
  const sharedLastKick = [ts, ...others.map(([, s]) => s)]
    .map((s) => s.lastKickAt)
    .filter((x): x is string => x !== undefined)
    .sort()
    .at(-1);

  // Progress since our last kick (a PR opened, merged or closed) means Devin is not stuck:
  // the kick budget is for kicks *without* progress.
  const prSig = session ? prSignature(session) : undefined;
  if (ts.kicks > 0 && ts.prSignatureAtKick !== undefined && prSig !== ts.prSignatureAtKick) {
    deps.log(`[${target.name}] pull requests changed since the last kick; resetting the kick count (${ts.kicks})`);
    ts.kicks = 0;
    ts.prSignatureAtKick = prSig;
  }
  // The cooldown keeps us from piling kicks onto a session that has not picked up the last
  // one yet. Once Devin has answered the last kick, the next kick need not wait.
  const answered = sharedLastKick !== undefined && devinRepliedSince(messages, Date.parse(sharedLastKick));

  // 4. Decide and act.
  const decision = decide({
    goalMet: goal.met,
    session,
    lastActivityMs: session ? lastActivity(session, messages) : null,
    state: { ...ts, lastKickAt: answered ? undefined : sharedLastKick },
    policy: target.policy,
    sessionPinned: Boolean(target.devin.sessionId),
    now,
  });

  switch (decision.kind) {
    case "done": {
      if (!dry) {
        if (ts.escalation) await closeEscalation(ts, deps, dry, "✅ Goal met. Closing this escalation.");
        ts.doneAt = new Date(now).toISOString();
        ts.doneBy = "goal";
        ts.goalHash = hash;
        await deps.notifier.announce(`✅ aikicker: goal met for \`${target.name}\` (${target.repos.join(", ")})${session ? ` — <${session.url}>` : ""}`);
      }
      return out("done", decision.reason, session, goal.results);
    }

    case "wait":
      return out("wait", decision.reason, session, goal.results);

    case "kick": {
      if (!session) throw new Error("unreachable: kick without session");
      const message = decision.afterGoal
        ? buildKeepGoingMessage(target, goal.results, decision.reason)
        : buildKickMessage(target, goal.results, decision.reason);
      await kick(session, message, ts, deps, dry, now);
      return out("kick", decision.reason, session, goal.results);
    }

    case "triage": {
      if (!session) throw new Error("unreachable: triage without session");
      const triage = await deps.llm.triageWaiting({
        goal: target.goal.description,
        unmet: formatResults(goal.results.filter((r) => r.passed !== true)),
        transcript: messages.slice(-TRANSCRIPT_FOR_TRIAGE).map((m) => ({ source: m.source, message: m.message })),
        conversationId: conversationId({ target, session }, "triage"),
      });
      if (triage.needs_human && target.policy.keepAlive) {
        // Never let the session rest: Devin proceeds on its best assumption; humans are told.
        const question = triage.question_for_human || triage.reason;
        const msg = [
          `${KICK_PREFIX} No human is available to answer right now: ${question}`,
          "Do not wait for an answer. Make the most reasonable assumption and continue, or — if no assumption is safe — record this item as deferred (with what you need from a human) and move on to the rest of the remaining work.",
          "",
          "Status of the completion checks:",
          formatResults(goal.results),
          "",
          completionMandate(target),
        ].join("\n");
        await kick(session, msg, ts, deps, dry, now);
        if (!dry) {
          await deps.notifier.announce(
            `ℹ️ aikicker: \`${target.name}\` asked for a human (${question}); keepAlive told Devin to proceed on its best assumption — <${session.url}>`,
          );
        }
        return out("kick", `${decision.reason}; needs a human (${triage.reason}), but keepAlive: told Devin to proceed`, session, goal.results);
      }
      if (triage.needs_human) {
        await escalate(target, ts, session, triage.reason, triage.question_for_human || triage.reason, deps, dry, now);
        return out("escalate", triage.reason, session, goal.results);
      }
      const msg = [
        `${KICK_PREFIX} ${triage.message_to_agent.trim()}`,
        "",
        "Status of the completion checks:",
        formatResults(goal.results),
        "",
        completionMandate(target),
      ].join("\n");
      await kick(session, msg, ts, deps, dry, now);
      return out("kick", `${decision.reason}; no human needed: ${triage.reason}`, session, goal.results);
    }

    case "escalate":
      await escalate(target, ts, session, decision.reason, decision.question, deps, dry, now);
      return out("escalate", decision.reason, session, goal.results);

    case "create": {
      if (dry) return out("create", decision.reason, session, goal.results);
      const created = await deps.devin.createSession({
        prompt: target.devin.prompt ?? buildCreatePrompt(target, goal.results),
        title: `aikicker: ${target.name}`,
        tags: target.devin.tags,
        repos: target.repos,
        playbookId: target.devin.playbookId,
        maxAcuLimit: target.devin.maxAcuLimit,
      });
      ts.sessionsCreated += 1;
      ts.sessionId = created.session_id;
      ts.kicks = 0;
      ts.lastKickAt = new Date(now).toISOString();
      return out("create", `${decision.reason}; created ${created.session_id}`, created, goal.results);
    }
  }
}

type EscalationResult = "open" | "forwarded" | "done";

async function handleEscalation(
  target: Target,
  ts: TargetState,
  session: DevinSession | null,
  hash: string,
  deps: RunnerDeps,
  dry: boolean,
  now: number,
): Promise<EscalationResult> {
  const esc = ts.escalation;
  if (!esc?.discordThreadId) return "open";

  const replies = await deps.notifier.fetchReplies(esc.discordThreadId, esc.discordLastSeenId);
  if (replies.length === 0) return "open";
  if (dry) {
    deps.log(`[${target.name}] (dry-run) ${replies.length} unprocessed human repl${replies.length === 1 ? "y" : "ies"}`);
    return "open";
  }

  const threadId = esc.discordThreadId;
  const toForward: HumanReply[] = [];
  for (const reply of replies) {
    esc.discordLastSeenId = reply.id;
    const command = reply.content.trim().toLowerCase();
    if (command === "!pause") {
      ts.paused = true;
      await deps.notifier.postToThread(threadId, "⏸️ Paused. aikicker will not kick or escalate until `!resume`.");
    } else if (command === "!resume") {
      ts.paused = false;
      ts.kicks = 0;
      await closeEscalation(ts, deps, dry, "▶️ Resumed. aikicker continues monitoring.");
      return "open";
    } else if (command === "!done") {
      ts.doneAt = new Date(now).toISOString();
      ts.doneBy = "human";
      ts.goalHash = hash;
      ts.paused = false;
      await closeEscalation(ts, deps, dry, "✅ Marked as done. aikicker stops watching this target.");
      return "done";
    } else if (reply.content.trim() !== "") {
      toForward.push(reply);
    }
  }
  if (toForward.length === 0) return "open";

  if (!session) {
    await deps.notifier.postToThread(threadId, "⚠️ There is no Devin session to forward the reply to.");
    return "open";
  }
  const body = toForward.map((r) => `${r.authorName}: ${r.content}`).join("\n\n");
  await deps.devin.sendMessage(
    session.session_id,
    `${KICK_PREFIX} Reply from a human supervisor (via Discord):\n\n${body}`,
  );
  // A human answered: give Devin a fresh kick budget and a cooldown before the next kick.
  ts.kicks = 0;
  ts.lastKickAt = new Date(now).toISOString();
  await closeEscalation(ts, deps, dry, `📨 Forwarded to Devin: <${session.url}>`);
  return "forwarded";
}

async function escalate(
  target: Target,
  ts: TargetState,
  session: DevinSession | null,
  reason: string,
  question: string,
  deps: RunnerDeps,
  dry: boolean,
  now: number,
): Promise<void> {
  if (dry) return;
  const opened = await deps.notifier.openEscalation({
    target: target.name,
    repos: target.repos,
    sessionUrl: session?.url ?? null,
    reason,
    question,
  });
  ts.escalation = {
    reason,
    sessionId: session?.session_id ?? null,
    openedAt: new Date(now).toISOString(),
    discordThreadId: opened.threadId,
    discordLastSeenId: opened.lastSeenId,
    sessionStatusKey: session ? statusKey(session) : undefined,
  };
}

async function closeEscalation(ts: TargetState, deps: RunnerDeps, dry: boolean, note: string): Promise<void> {
  const threadId = ts.escalation?.discordThreadId;
  if (dry) return;
  ts.escalation = undefined;
  if (threadId) await deps.notifier.postToThread(threadId, note);
}

async function kick(
  session: DevinSession,
  message: string,
  ts: TargetState,
  deps: RunnerDeps,
  dry: boolean,
  now: number,
): Promise<void> {
  if (dry) return;
  await deps.devin.sendMessage(session.session_id, message);
  ts.kicks += 1;
  ts.lastKickAt = new Date(now).toISOString();
  ts.prSignatureAtKick = prSignature(session);
}

/** Fingerprint of the session's PRs and their states. */
export function prSignature(session: DevinSession): string {
  return createHash("sha256")
    .update(
      session.pull_requests
        .map((p) => `${p.pr_url}=${p.pr_state ?? ""}`)
        .sort()
        .join("\n"),
    )
    .digest("hex")
    .slice(0, 16);
}

function devinRepliedSince(messages: DevinMessage[], sinceMs: number): boolean {
  return messages.some((m) => m.source === "devin" && toEpochMs(m.created_at) > sinceMs);
}

export function buildKickMessage(target: Target, results: CheckResult[], reason: string): string {
  const goal = target.goal.description?.trim();
  return [
    `${KICK_PREFIX} The task is not complete yet (${reason}).`,
    "",
    ...(goal ? ["Goal:", goal, ""] : []),
    "Status of the completion checks:",
    formatResults(results),
    "",
    completionMandate(target),
  ].join("\n");
}

/** Kick for keepAlive targets whose completion checks already pass. */
export function buildKeepGoingMessage(target: Target, results: CheckResult[], reason: string): string {
  return [
    `${KICK_PREFIX} Keep going — this session should not rest (${reason}).`,
    "",
    "Status of the completion checks:",
    formatResults(results),
    "",
    "Even if you believe the work is complete, do not stop: re-verify the whole project against your original instructions (and the goal, if any), close any gap, deferred item or unmerged PR you find, then pick the next most valuable improvement — performance, correctness, edge cases, tests, robustness, documentation — and keep landing them one after another.",
    completionMandate(target),
  ].join("\n");
}

/**
 * Appended to every kick: the objective is finishing the whole project, not
 * the next step, so the agent should not stop and wait between steps.
 */
export function completionMandate(target: Target): string {
  if (target.policy.keepAlive) {
    return [
      "This project has no finish line: carry everything in your original instructions through, and once the planned features are done, keep improving the project — performance, correctness, edge cases, tests, robustness and documentation. Never treat the current step or PR as the end.",
      "Keep going through all of the remaining work one item after another, without stopping between steps. Do not end your turn to wait for a reminder, a review or confirmation; use your best judgment.",
      "Do not stop at all: if something can only be provided by a human (credentials, access, a product decision), record it as deferred with exactly what is needed, work around it if you safely can, and continue with everything else.",
    ].join("\n");
  }
  const objective = target.goal.description
    ? "The objective is to fully achieve the goal above"
    : "The objective of this session is to complete the entire project described in your original instructions";
  return [
    `${objective} — not just the current step or PR.`,
    "Keep going through all of the remaining work (next PRs, next phases or cohorts, fixes for failing checks) one after another, without stopping between steps. Do not end your turn after a step to wait for a reminder or for confirmation; use your best judgment on anything within the task.",
    "Only stop when the whole project is complete and nothing is left, or when you are truly blocked on something only a human can provide (credentials, access, a product decision) — in that case say so explicitly and explain exactly what you need.",
  ].join("\n");
}

export function buildCreatePrompt(target: Target, results: CheckResult[]): string {
  return [
    `Repositories: ${target.repos.join(", ")}`,
    "",
    "Goal:",
    // Config validation requires a description (or devin.prompt) when sessions may be created.
    (target.goal.description ?? "").trim(),
    "",
    "The task is complete only when all of these acceptance checks pass:",
    formatResults(results),
    "",
    "Work autonomously. Open a pull request for your changes. Ask a human only if you need something only a human can provide.",
  ].join("\n");
}

function otherTargetsOnSession(all: State, self: string, sessionId: string): [string, TargetState][] {
  return Object.entries(all.targets).filter(([name, s]) => name !== self && s.sessionId === sessionId && !s.doneAt);
}

function statusKey(s: DevinSession): string {
  return `${s.session_id}:${s.status}:${s.status_detail ?? ""}`;
}

/** Fingerprint of the parts of a target that define "done". */
export function targetHash(t: Target): string {
  return createHash("sha256")
    .update(JSON.stringify({ repos: t.repos, goal: t.goal, sessionId: t.devin.sessionId ?? null, tags: t.devin.tags }))
    .digest("hex")
    .slice(0, 16);
}

function nowOf(deps: RunnerDeps): number {
  return deps.now ? deps.now() : Date.now();
}

