import assert from "node:assert/strict";
import { test } from "node:test";
import { evaluateGoal } from "../src/checks.ts";
import { runOnce, type RunnerDeps } from "../src/engine/runner.ts";
import { emptyState } from "../src/state.ts";
import { checkDeps, FakeDevin, FakeGitHub, FakeLlm, FakeNotifier, makeConfig, makeTarget, NOW, okRunner, pull, session } from "./helpers.ts";

const repos = ["acme/api", "acme/web"];
const multiSession = session({
  pull_requests: [
    { pr_url: "https://github.com/acme/api/pull/3" },
    { pr_url: "https://github.com/acme/web/pull/8" },
    { pr_url: "https://github.com/acme/web/pull/9" },
    { pr_url: "https://github.com/acme/unrelated/pull/1" },
  ],
});

class RepoGitHub extends FakeGitHub {
  byRepo = new Map<string, ReturnType<typeof pull>>();
  override async getPull(repo: string, n: number) {
    return this.byRepo.get(`${repo}#${n}`) ?? null;
  }
}

function gh() {
  const g = new RepoGitHub();
  g.byRepo.set("acme/api#3", pull(3, { merged: true, state: "closed", head: { sha: "api3", ref: "f" } }));
  g.byRepo.set("acme/web#9", pull(9, { head: { sha: "web9", ref: "f" } }));
  return g;
}

test("pr check without repo requires the newest PR in every repo that has one", async () => {
  const target = makeTarget({ repo: undefined, repos, goal: { description: "x", checks: [{ type: "pr", state: "merged" }] } });
  const res = await evaluateGoal({ target, session: multiSession, messages: [] }, checkDeps(gh()));
  assert.equal(res.met, false);
  assert.match(res.results[0]!.detail, /acme\/web#9 is open, not merged/);
  assert.doesNotMatch(res.results[0]!.detail, /api#3/); // only failures are listed
  assert.doesNotMatch(res.results[0]!.detail, /unrelated/);
});

test("pr check scoped to one repo ignores the others", async () => {
  const target = makeTarget({ repo: undefined, repos, goal: { description: "x", checks: [{ type: "pr", repo: "acme/api" }] } });
  const res = await evaluateGoal({ target, session: multiSession, messages: [] }, checkDeps(gh()));
  assert.equal(res.met, true);
  assert.match(res.results[0]!.detail, /acme\/api#3 is merged/);
});

test("ci check looks up checks in each PR's own repository", async () => {
  const g = gh();
  g.checks.set("api3", [{ name: "test", status: "completed", conclusion: "success" }]);
  g.checks.set("web9", [{ name: "e2e", status: "completed", conclusion: "failure" }]);
  const target = makeTarget({ repo: undefined, repos, goal: { description: "x", checks: [{ type: "ci" }] } });
  const res = await evaluateGoal({ target, session: multiSession, messages: [] }, checkDeps(g));
  assert.equal(res.met, false);
  assert.match(res.results[0]!.detail, /failing on acme\/web#9: e2e/);
});

test("file check reads from the named repo", async () => {
  const g = new FakeGitHub();
  const seen: string[] = [];
  g.getFile = async (repo: string, path: string) => {
    seen.push(`${repo}:${path}`);
    return "ok";
  };
  const target = makeTarget({ repo: undefined, repos, goal: { description: "x", checks: [{ type: "file", repo: "acme/web", path: "a.txt" }] } });
  await evaluateGoal({ target, session: null, messages: [] }, checkDeps(g));
  assert.deepEqual(seen, ["acme/web:a.txt"]);
});

test("llm evidence covers PRs of every repo and notes out-of-scope PRs", async () => {
  const g = gh();
  const llm = new FakeLlm();
  const target = makeTarget({ repo: undefined, repos, goal: { description: "x", checks: [{ type: "llm" }] } });
  await evaluateGoal({ target, session: multiSession, messages: [] }, checkDeps(g, llm));
  const ev = llm.judgeCalls[0]!.evidence;
  assert.match(ev, /Pull request acme\/api#3/);
  assert.match(ev, /Pull request acme\/web#9/);
  assert.match(ev, /outside the target's scope.*acme\/unrelated#1/);
});

test("created sessions get all target repos", async () => {
  const config = makeConfig([{ name: "t1", repos, goal: { description: "x", checks: [{ type: "pr" }] }, policy: { onSessionEnded: "create" } }]);
  const devin = new FakeDevin(null);
  const deps: RunnerDeps = { devin, github: new FakeGitHub(), llm: new FakeLlm(), notifier: new FakeNotifier(), runCommand: okRunner, log: () => {}, now: () => NOW };
  await runOnce(config, emptyState(), deps);
  assert.deepEqual(devin.created[0]!.repos, repos);
});

test("targets sharing one session share the kick cooldown and escalation", async () => {
  const config = makeConfig([
    { name: "api", repo: "acme/api", goal: { description: "x", checks: [{ type: "pr" }] } },
    { name: "web", repo: "acme/web", goal: { description: "y", checks: [{ type: "pr" }] } },
  ]);
  const devin = new FakeDevin(session({ status_detail: "finished" }));
  const notifier = new FakeNotifier();
  const deps: RunnerDeps = { devin, github: new FakeGitHub(), llm: new FakeLlm(), notifier, runCommand: okRunner, log: () => {}, now: () => NOW };
  const state = emptyState();

  const outcomes = await runOnce(config, state, deps);
  assert.deepEqual(outcomes.map((o) => o.action), ["kick", "wait"]);
  assert.match(outcomes[1]!.reason, /cooldown/);
  assert.equal(devin.sent.length, 1);

  devin.current!.status_detail = "waiting_for_approval";
  const again = await runOnce(config, state, deps);
  assert.deepEqual(again.map((o) => o.action), ["escalate", "wait"]);
  assert.match(again[1]!.reason, /target api is already waiting for a human/);
  assert.equal(notifier.opened.length, 1);
});
