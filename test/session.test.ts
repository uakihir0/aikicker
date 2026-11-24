import assert from "node:assert/strict";
import { test } from "node:test";
import { type VerdictCache, evaluateGoal, formatTranscript } from "../src/checks.ts";
import type { DevinMessage } from "../src/devin/client.ts";
import { runOnce, type RunnerDeps } from "../src/engine/runner.ts";
import type { GoalVerdict } from "../src/llm/llm.ts";
import { emptyState } from "../src/state.ts";
import { checkDeps, FakeDevin, FakeGitHub, FakeLlm, FakeNotifier, makeConfig, makeTarget, NOW, okRunner, sec, session } from "./helpers.ts";

const msg = (i: number, source: string, message: string): DevinMessage => ({ event_id: `e${i}`, source, message, created_at: 1795000000 + i });
const sessionTarget = () => makeTarget({ goal: { checks: [{ type: "session" }] } });

test("transcript keeps the first instruction, labels speakers, and notes omitted messages", () => {
  const messages = [
    msg(0, "user", "Implement the spec in SPEC.md"),
    ...Array.from({ length: 10 }, (_, i) => msg(i + 1, "devin", `step ${i + 1}`)),
    msg(11, "user", "[aikicker] The task is not complete yet"),
    msg(12, "devin", "Next I will implement phase 3."),
  ];
  const t = formatTranscript(messages, 3);
  assert.match(t, /^\[initial instructions\]\n\n--- User @ .*\nImplement the spec/);
  assert.match(t, /\[9 message\(s\) omitted\]/);
  assert.match(t, /--- aikicker @/);
  assert.match(t, /--- Devin @ .*\nNext I will implement phase 3\.$/);
  assert.doesNotMatch(t, /step 9\n/);
});

test("session check is skipped while Devin is working", async () => {
  const llm = new FakeLlm();
  const res = await evaluateGoal(
    { target: sessionTarget(), session: session({ status_detail: "working" }), messages: [msg(0, "user", "go")] },
    checkDeps(undefined, llm),
  );
  assert.equal(res.met, false);
  assert.equal(res.results[0]!.passed, null);
  assert.equal(llm.sessionCalls.length, 0);
});

test("session check judges stopped sessions and reuses the verdict while nothing changed", async () => {
  const llm = new FakeLlm();
  const store = new Map<string, GoalVerdict>();
  const cache: VerdictCache = { get: (k) => store.get(k), set: (k, v) => void store.set(k, v) };
  const deps = { ...checkDeps(undefined, llm), verdictCache: cache };
  const messages = [msg(0, "user", "Build it"), msg(1, "devin", "Phase 1 done. Phase 2 next.")];

  let res = await evaluateGoal({ target: sessionTarget(), session: session({ status: "suspended", status_detail: "inactivity" }), messages }, deps);
  assert.equal(res.met, false);
  assert.equal(res.results[0]!.detail, "phase 2 still pending");
  assert.equal(llm.sessionCalls[0]!.status, "suspended/inactivity");

  // Same conversation (status changes alone do not matter): cached.
  res = await evaluateGoal({ target: sessionTarget(), session: session({ status_detail: "waiting_for_user" }), messages }, deps);
  assert.equal(llm.sessionCalls.length, 1);
  assert.match(res.results[0]!.detail, /\(cached\)$/);

  // A new message invalidates the cache.
  await evaluateGoal(
    { target: sessionTarget(), session: session({ status_detail: "finished" }), messages: [...messages, msg(2, "devin", "All done.")] },
    deps,
  );
  assert.equal(llm.sessionCalls.length, 2);
});

test("a session suspended for inactivity with remaining work is woken up with that work", async () => {
  const config = makeConfig([{ name: "sai", repo: "acme/sai", devin: { sessionId: "devin-1" } }]);
  const devin = new FakeDevin(session({ status: "suspended", status_detail: "inactivity", updated_at: sec(NOW) - 7200 }));
  devin.messages = [msg(0, "user", "Implement the whole language spec"), msg(1, "devin", "Parser done. Next: type checker.")];
  const llm = new FakeLlm();
  llm.sessionVerdict = { met: false, reason: "The type checker is still to be implemented." };
  const deps: RunnerDeps = { devin, github: new FakeGitHub(), llm, notifier: new FakeNotifier(), runCommand: okRunner, log: () => {}, now: () => NOW };
  const state = emptyState();

  const [o] = await runOnce(config, state, deps);
  assert.equal(o!.action, "kick");
  assert.equal(devin.sent.length, 1);
  assert.match(devin.sent[0]!.message, /The type checker is still to be implemented\./);
  assert.match(devin.sent[0]!.message, /complete the entire project described in your original instructions — not just the current step/);
  assert.equal(Object.keys(state.targets.sai!.verdicts).length, 1);
});

test("a finished session whose conversation says it is done completes the target", async () => {
  const config = makeConfig([{ name: "t", repo: "acme/x", devin: { sessionId: "devin-1" } }]);
  const devin = new FakeDevin(session({ status_detail: "finished" }));
  devin.messages = [msg(0, "user", "Do X"), msg(1, "devin", "X is fully implemented and merged. Nothing left.")];
  const llm = new FakeLlm();
  llm.sessionVerdict = { met: true, reason: "Devin reports X complete with nothing remaining." };
  const notifier = new FakeNotifier();
  const deps: RunnerDeps = { devin, github: new FakeGitHub(), llm, notifier, runCommand: okRunner, log: () => {}, now: () => NOW };
  const [o] = await runOnce(config, emptyState(), deps);
  assert.equal(o!.action, "done");
  assert.equal(notifier.announcements.length, 1);
});
