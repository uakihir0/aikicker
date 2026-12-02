import assert from "node:assert/strict";
import { test } from "node:test";
import { runOnce, type RunnerDeps } from "../src/engine/runner.ts";
import { emptyState } from "../src/state.ts";
import { FakeDevin, FakeGitHub, FakeLlm, FakeNotifier, makeConfig, NOW, okRunner, pull, sec, session } from "./helpers.ts";

const MIN = 60_000;

function setup(opts: { policy?: Record<string, unknown>; devin?: Record<string, unknown> } = {}) {
  const config = makeConfig([
    {
      name: "t1",
      repo: "acme/app",
      goal: { description: "Ship it", checks: [{ type: "pr", state: "merged" }] },
      policy: opts.policy ?? {},
      devin: opts.devin ?? {},
    },
  ]);
  const devin = new FakeDevin(session({ pull_requests: [{ pr_url: "https://github.com/acme/app/pull/1" }] }));
  const github = new FakeGitHub();
  github.pulls.set(1, pull(1));
  const llm = new FakeLlm();
  const notifier = new FakeNotifier();
  let now = NOW;
  const logs: string[] = [];
  const deps: RunnerDeps = { devin, github, llm, notifier, runCommand: okRunner, log: (m) => logs.push(m), now: () => now };
  const state = emptyState();
  return {
    config, devin, github, llm, notifier, state, logs,
    advance: (ms: number) => {
      now += ms;
    },
    tick: (dryRun = false) => runOnce(config, state, deps, { dryRun }),
    get now() {
      return now;
    },
  };
}

test("finished-but-unmet session is kicked, then cooldown, then kicked again", async () => {
  const s = setup();
  s.devin.current!.status_detail = "finished";

  let [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.equal(s.devin.sent.length, 1);
  assert.match(s.devin.sent[0]!.message, /^\[aikicker\] The task is not complete yet/);
  assert.match(s.devin.sent[0]!.message, /\[FAIL\] pr: merged/);
  assert.equal(s.state.targets.t1!.kicks, 1);

  s.advance(10 * MIN);
  [o] = await s.tick();
  assert.equal(o!.action, "wait");

  s.advance(30 * MIN);
  [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.equal(s.state.targets.t1!.kicks, 2);
});

test("goal met is announced once and the target is then skipped", async () => {
  const s = setup();
  s.github.pulls.set(1, pull(1, { merged: true, state: "closed" }));
  let [o] = await s.tick();
  assert.equal(o!.action, "done");
  assert.equal(s.notifier.announcements.length, 1);
  [o] = await s.tick();
  assert.equal(o!.action, "skip");
  assert.equal(s.notifier.announcements.length, 1);
});

test("changing the goal re-arms a done target", async () => {
  const s = setup();
  s.github.pulls.set(1, pull(1, { merged: true, state: "closed" }));
  await s.tick();
  s.config.targets[0]!.goal.description = "Ship it, v2";
  const [o] = await s.tick();
  assert.equal(o!.action, "done");
  assert.equal(s.notifier.announcements.length, 2);
});

test("waiting_for_user: triage decides no human is needed and kicks with its message", async () => {
  const s = setup();
  s.devin.current!.status_detail = "waiting_for_user";
  s.devin.messages = [{ event_id: "e1", source: "devin", message: "Shall I proceed with opening the PR?", created_at: sec(NOW) }];
  const [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.equal(s.llm.triageCalls.length, 1);
  assert.match(s.llm.triageCalls[0]!.transcript[0]!.message, /Shall I proceed/);
  assert.match(s.devin.sent[0]!.message, /^\[aikicker\] Go ahead\./);
});

test("waiting_for_user that needs a human escalates, and a Discord reply is forwarded", async () => {
  const s = setup();
  s.devin.current!.status_detail = "waiting_for_user";
  s.llm.triage = { needs_human: true, reason: "needs API key", question_for_human: "Which Stripe account?", message_to_agent: "" };

  let [o] = await s.tick();
  assert.equal(o!.action, "escalate");
  assert.equal(s.notifier.opened.length, 1);
  assert.equal(s.notifier.opened[0]!.question, "Which Stripe account?");
  assert.equal(s.state.targets.t1!.escalation?.discordThreadId, "thread-1");
  assert.equal(s.devin.sent.length, 0);

  // No reply yet: keep waiting, do not re-escalate or kick.
  s.advance(60 * MIN);
  [o] = await s.tick();
  assert.equal(o!.action, "wait");
  assert.equal(s.notifier.opened.length, 1);

  // Human replies in the thread.
  s.notifier.replies = [{ id: "1000", authorId: "u1", authorName: "alice", content: "Use the test account acct_123" }];
  s.advance(15 * MIN);
  [o] = await s.tick();
  assert.equal(o!.action, "forward");
  assert.equal(s.devin.sent.length, 1);
  assert.match(s.devin.sent[0]!.message, /alice: Use the test account acct_123/);
  assert.equal(s.state.targets.t1!.escalation, undefined);
  assert.equal(s.state.targets.t1!.kicks, 0);
  assert.ok(s.notifier.posts.some((p) => p.threadId === "thread-1" && /Forwarded to Devin/.test(p.text)));
});

test("escalation closes when the session state changes (human answered in Devin)", async () => {
  const s = setup();
  s.devin.current!.status_detail = "waiting_for_approval";
  let [o] = await s.tick();
  assert.equal(o!.action, "escalate");

  s.devin.current!.status_detail = "working";
  s.devin.current!.updated_at = sec(NOW);
  [o] = await s.tick();
  assert.equal(o!.action, "wait");
  assert.equal(s.state.targets.t1!.escalation, undefined);
  assert.ok(s.notifier.posts.some((p) => /resumes monitoring/.test(p.text)));
});

test("!pause, !resume and !done commands", async () => {
  const s = setup();
  s.devin.current!.status_detail = "waiting_for_approval";
  await s.tick();

  s.notifier.replies = [{ id: "10", authorId: "u1", authorName: "alice", content: "!pause" }];
  let [o] = await s.tick();
  assert.equal(o!.action, "skip");
  assert.equal(s.state.targets.t1!.paused, true);

  s.notifier.replies.push({ id: "11", authorId: "u1", authorName: "alice", content: "!resume" });
  [o] = await s.tick();
  assert.equal(s.state.targets.t1!.paused, false);
  assert.equal(o!.action, "escalate"); // still waiting for approval -> escalates afresh
  assert.equal(s.notifier.opened.length, 2);

  s.notifier.replies = [{ id: "20", authorId: "u1", authorName: "alice", content: "!done" }];
  [o] = await s.tick();
  assert.equal(o!.action, "done");
  [o] = await s.tick();
  assert.equal(o!.action, "skip");
});

test("kick limit leads to an escalation", async () => {
  const s = setup({ policy: { maxKicks: 1, kickCooldownMinutes: 0 } });
  s.devin.current!.status_detail = "finished";
  let [o] = await s.tick();
  assert.equal(o!.action, "kick");
  [o] = await s.tick();
  assert.equal(o!.action, "escalate");
  assert.match(o!.reason, /maxKicks=1/);
});

test("ended session with onSessionEnded=create starts a new tagged session", async () => {
  const s = setup({ policy: { onSessionEnded: "create" } });
  s.devin.current!.status = "exit";
  s.devin.current!.status_detail = null;
  const [o] = await s.tick();
  assert.equal(o!.action, "create");
  assert.equal(s.devin.created.length, 1);
  assert.deepEqual(s.devin.created[0]!.tags, ["aikicker:t1"]);
  assert.deepEqual(s.devin.created[0]!.repos, ["acme/app"]);
  assert.match(s.devin.created[0]!.prompt, /Ship it/);
  assert.equal(s.state.targets.t1!.sessionsCreated, 1);
  assert.equal(s.state.targets.t1!.sessionId, "devin-new-1");
});

test("a new session resets the kick counter", async () => {
  const s = setup({ policy: { kickCooldownMinutes: 0 } });
  s.devin.current!.status_detail = "finished";
  await s.tick();
  assert.equal(s.state.targets.t1!.kicks, 1);
  s.devin.current = session({ session_id: "devin-2", status_detail: "finished" });
  await s.tick();
  assert.equal(s.state.targets.t1!.sessionId, "devin-2");
  assert.equal(s.state.targets.t1!.kicks, 1);
});

test("dry-run changes nothing", async () => {
  const s = setup();
  s.devin.current!.status_detail = "finished";
  const [o] = await s.tick(true);
  assert.equal(o!.action, "kick");
  assert.equal(s.devin.sent.length, 0);
  assert.equal(s.state.targets.t1!.kicks, 0);
});

test("errors in one target are reported, not thrown", async () => {
  const s = setup();
  s.devin.listMessages = async () => {
    throw new Error("Devin API down");
  };
  const [o] = await s.tick();
  assert.equal(o!.action, "error");
  assert.match(o!.reason, /Devin API down/);
});

test("a session that answered the last kick and stopped again is kicked without waiting for the cooldown", async () => {
  const s = setup();
  s.devin.current!.status_detail = "finished";
  await s.tick();
  assert.equal(s.devin.sent.length, 1);

  // Devin replied 2 minutes after the kick, then stopped again.
  s.advance(5 * MIN);
  s.devin.messages = [{ event_id: "d1", source: "devin", message: "Merged #1. Continuing next turn.", created_at: sec(s.now - 3 * MIN) }];
  const [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.equal(s.devin.sent.length, 2);
});

test("no reply since the last kick keeps the cooldown", async () => {
  const s = setup();
  s.devin.current!.status_detail = "finished";
  s.devin.messages = [{ event_id: "d0", source: "devin", message: "old", created_at: sec(NOW - 60 * MIN) }];
  await s.tick();
  s.advance(5 * MIN);
  const [o] = await s.tick();
  assert.equal(o!.action, "wait");
  assert.match(o!.reason, /cooldown/);
});

test("PR progress since the last kick resets the kick count", async () => {
  const s = setup({ policy: { maxKicks: 2, kickCooldownMinutes: 0 } });
  s.devin.current!.status_detail = "finished";
  await s.tick();
  await s.tick();
  assert.equal(s.state.targets.t1!.kicks, 2);

  // Without progress the next tick escalates; with a merged PR it kicks again.
  s.devin.current!.pull_requests = [{ pr_url: "https://github.com/acme/app/pull/1", pr_state: "merged" }];
  const [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.equal(s.state.targets.t1!.kicks, 1);
  assert.ok(s.logs.some((l) => /resetting the kick count/.test(l)));
});

test("every kick, including triage kicks, carries the complete-the-project mandate", async () => {
  const s = setup({ policy: { kickCooldownMinutes: 0 } });
  s.devin.current!.status_detail = "finished";
  await s.tick();
  s.devin.current!.status_detail = "waiting_for_user";
  await s.tick();
  assert.equal(s.devin.sent.length, 2);
  for (const { message } of s.devin.sent) {
    assert.match(message, /The objective is to fully achieve the goal above — not just the current step or PR\./);
    assert.match(message, /Do not end your turn after a step to wait for a reminder/);
  }
  assert.match(s.devin.sent[1]!.message, /^\[aikicker\] Go ahead\./);
});

test("a goal-met target is watched again when the session has new messages", async () => {
  const s = setup();
  s.github.pulls.set(1, pull(1, { merged: true, state: "closed" }));
  await s.tick();
  assert.ok(s.state.targets.t1!.doneAt);

  let [o] = await s.tick();
  assert.equal(o!.action, "skip");

  s.advance(10 * MIN);
  s.devin.messages = [{ event_id: "u2", source: "user", message: "Next: add dark mode too", created_at: sec(s.now) }];
  s.github.pulls.set(1, pull(1)); // new work, goal no longer met
  s.devin.current!.status_detail = "finished";
  [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.ok(s.logs.some((l) => /new session activity since the goal was met; watching again/.test(l)));
});

test("!done by a human stays done even with new session activity", async () => {
  const s = setup();
  s.devin.current!.status_detail = "waiting_for_approval";
  await s.tick();
  s.notifier.replies = [{ id: "5", authorId: "u1", authorName: "alice", content: "!done" }];
  await s.tick();
  s.devin.messages = [{ event_id: "d9", source: "devin", message: "more", created_at: sec(s.now + 60_000) }];
  const [o] = await s.tick();
  assert.equal(o!.action, "skip");
  assert.match(o!.reason, /marked done by a human/);
});

test("archived sessions are never woken", async () => {
  const s = setup({ policy: { keepAlive: true } });
  s.devin.current!.status = "suspended";
  s.devin.current!.status_detail = "user_request";
  s.devin.current!.is_archived = true;
  const [o] = await s.tick();
  assert.equal(o!.action, "skip");
  assert.equal(s.devin.sent.length, 0);
});

test("keepAlive wakes sessions a user put to sleep", async () => {
  const s = setup({ policy: { keepAlive: true } });
  s.devin.current!.status = "suspended";
  s.devin.current!.status_detail = "user_request";
  const [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.match(s.devin.sent[0]!.message, /Do not stop at all/);
});

test("keepAlive keeps a goal-met session going when it stops, and never marks it done", async () => {
  const s = setup({ policy: { keepAlive: true } });
  s.github.pulls.set(1, pull(1, { merged: true, state: "closed" }));
  let [o] = await s.tick(); // working
  assert.equal(o!.action, "wait");
  s.devin.current!.status_detail = "finished";
  [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.match(s.devin.sent[0]!.message, /^\[aikicker\] Keep going — this session should not rest/);
  assert.match(s.devin.sent[0]!.message, /re-verify the whole project against your original instructions/);
  assert.equal(s.state.targets.t1!.doneAt, undefined);
  assert.equal(s.notifier.announcements.length, 0);
});

test("keepAlive tells Devin to proceed instead of escalating, and ignores maxKicks", async () => {
  const s = setup({ policy: { keepAlive: true, maxKicks: 1, kickCooldownMinutes: 0 } });
  s.devin.current!.status_detail = "waiting_for_user";
  s.llm.triage = { needs_human: true, reason: "needs a product decision", question_for_human: "Which theme?", message_to_agent: "" };
  let [o] = await s.tick();
  assert.equal(o!.action, "kick");
  assert.match(s.devin.sent[0]!.message, /No human is available to answer right now: Which theme\?/);
  assert.match(s.devin.sent[0]!.message, /record this item as deferred/);
  assert.equal(s.notifier.opened.length, 0);
  assert.equal(s.notifier.announcements.length, 1);

  s.devin.current!.status_detail = "finished";
  [o] = await s.tick(); // kicks (1) >= maxKicks (1), still kicks
  assert.equal(o!.action, "kick");
  assert.equal(s.devin.sent.length, 2);
});
