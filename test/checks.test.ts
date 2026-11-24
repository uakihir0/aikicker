import assert from "node:assert/strict";
import { test } from "node:test";
import { evaluateGoal } from "../src/checks.ts";
import { checkDeps, FakeGitHub, FakeLlm, makeTarget, pull, session } from "./helpers.ts";

const prSession = session({ pull_requests: [{ pr_url: "https://github.com/acme/app/pull/7" }, { pr_url: "https://github.com/other/repo/pull/99" }] });

test("pr check uses the newest PR Devin reported for the target repo", async () => {
  const gh = new FakeGitHub();
  gh.pulls.set(7, pull(7, { merged: true, state: "closed" }));
  const res = await evaluateGoal({ target: makeTarget(), session: prSession, messages: [] }, checkDeps(gh));
  assert.equal(res.met, true);
  assert.match(res.results[0]!.detail, /#7 is merged/);
});

test("pr check fails when no PR is reported", async () => {
  const res = await evaluateGoal({ target: makeTarget(), session: session(), messages: [] }, checkDeps());
  assert.equal(res.met, false);
  assert.match(res.results[0]!.detail, /no pull request/);
});

test("ci check reports failing, pending, and missing checks", async () => {
  const gh = new FakeGitHub();
  gh.pulls.set(7, pull(7));
  const target = makeTarget({ goal: { description: "x", checks: [{ type: "ci" }] } });

  gh.checks.set("sha7", [
    { name: "build", status: "completed", conclusion: "success" },
    { name: "test", status: "completed", conclusion: "failure" },
  ]);
  let res = await evaluateGoal({ target, session: prSession, messages: [] }, checkDeps(gh));
  assert.equal(res.met, false);
  assert.match(res.results[0]!.detail, /test \(failure\)/);

  gh.checks.set("sha7", [{ name: "test", status: "in_progress", conclusion: null }]);
  res = await evaluateGoal({ target, session: prSession, messages: [] }, checkDeps(gh));
  assert.match(res.results[0]!.detail, /still running/);

  const required = makeTarget({ goal: { description: "x", checks: [{ type: "ci", required: ["lint"] }] } });
  res = await evaluateGoal({ target: required, session: prSession, messages: [] }, checkDeps(gh));
  assert.match(res.results[0]!.detail, /missing checks.*lint/);

  gh.checks.set("sha7", [{ name: "test", status: "completed", conclusion: "success" }, { name: "x", status: "completed", conclusion: "skipped" }]);
  res = await evaluateGoal({ target, session: prSession, messages: [] }, checkDeps(gh));
  assert.equal(res.met, true);
});

test("file check supports contains, matches and exists:false", async () => {
  const gh = new FakeGitHub();
  gh.files.set("README.md", "Hello\nversion: 2.0\n");
  const run = (check: Record<string, unknown>) =>
    evaluateGoal({ target: makeTarget({ goal: { description: "x", checks: [check] } }), session: null, messages: [] }, checkDeps(gh));

  assert.equal((await run({ type: "file", path: "README.md", contains: "Hello" })).met, true);
  assert.equal((await run({ type: "file", path: "README.md", matches: "^version: 2\\." })).met, true);
  assert.equal((await run({ type: "file", path: "README.md", contains: "Bye" })).met, false);
  assert.equal((await run({ type: "file", path: "missing.md" })).met, false);
  assert.equal((await run({ type: "file", path: "missing.md", exists: false })).met, true);
});

test("command check passes on exit 0 and reports output tail on failure", async () => {
  const target = makeTarget({ goal: { description: "x", checks: [{ type: "command", run: "make check" }] } });
  const fail = await evaluateGoal(
    { target, session: null, messages: [] },
    checkDeps(undefined, undefined, async () => ({ exitCode: 2, output: "boom\n" })),
  );
  assert.equal(fail.met, false);
  assert.match(fail.results[0]!.detail, /exited with 2:\nboom/);
});

test("llm check is skipped until deterministic checks pass, then judged", async () => {
  const gh = new FakeGitHub();
  const llm = new FakeLlm();
  llm.verdict = { met: false, reason: "persistence missing" };
  const target = makeTarget({
    goal: { description: "Dark mode", checks: [{ type: "pr", state: "merged" }, { type: "llm", criterion: "theme persists" }] },
  });

  gh.pulls.set(7, pull(7));
  let res = await evaluateGoal({ target, session: prSession, messages: [] }, checkDeps(gh, llm));
  assert.equal(res.results[1]!.passed, null);
  assert.equal(llm.judgeCalls.length, 0);

  gh.pulls.set(7, pull(7, { merged: true, state: "closed", title: "Add dark mode" }));
  gh.pullFiles = [{ filename: "src/theme.ts", status: "added", additions: 10, deletions: 0, patch: "+export const dark = true" }];
  res = await evaluateGoal({ target, session: prSession, messages: [] }, checkDeps(gh, llm));
  assert.equal(res.met, false);
  assert.equal(res.results[1]!.detail, "persistence missing");
  assert.equal(llm.judgeCalls[0]!.criterion, "theme persists");
  assert.match(llm.judgeCalls[0]!.evidence, /Add dark mode/);
  assert.match(llm.judgeCalls[0]!.evidence, /export const dark/);
});

test("no checks configured means the session conversation is judged", async () => {
  const llm = new FakeLlm();
  llm.sessionVerdict = { met: true, reason: "all done" };
  const target = makeTarget({ goal: {} });
  const res = await evaluateGoal(
    { target, session: session({ status_detail: "finished" }), messages: [{ event_id: "1", source: "devin", message: "Done!", created_at: 1 }] },
    checkDeps(undefined, llm),
  );
  assert.equal(res.met, true);
  assert.equal(llm.sessionCalls.length, 1);
  assert.equal(llm.judgeCalls.length, 0);
});
