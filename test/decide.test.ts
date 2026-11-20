import assert from "node:assert/strict";
import { test } from "node:test";
import { decide, type DecideInput } from "../src/engine/decide.ts";
import { emptyTargetState } from "../src/state.ts";
import { makeTarget, NOW, sec, session } from "./helpers.ts";

const MIN = 60_000;

function input(overrides: Partial<DecideInput> = {}): DecideInput {
  return {
    goalMet: false,
    session: session(),
    lastActivityMs: NOW - MIN,
    state: emptyTargetState(),
    policy: makeTarget().policy,
    sessionPinned: false,
    now: NOW,
    ...overrides,
  };
}

test("goal met wins over everything", () => {
  assert.equal(decide(input({ goalMet: true, session: null })).kind, "done");
});

test("working session with recent activity waits", () => {
  assert.equal(decide(input()).kind, "wait");
});

test("working session without activity beyond stallMinutes is kicked", () => {
  const d = decide(input({ lastActivityMs: NOW - 61 * MIN }));
  assert.equal(d.kind, "kick");
});

test("finished session with unmet goal is kicked", () => {
  assert.equal(decide(input({ session: session({ status_detail: "finished" }) })).kind, "kick");
});

test("waiting_for_user goes to triage", () => {
  assert.equal(decide(input({ session: session({ status_detail: "waiting_for_user" }) })).kind, "triage");
});

test("waiting_for_approval escalates", () => {
  assert.equal(decide(input({ session: session({ status_detail: "waiting_for_approval" }) })).kind, "escalate");
});

test("cooldown holds a kick", () => {
  const state = { ...emptyTargetState(), kicks: 1, lastKickAt: new Date(NOW - 10 * MIN).toISOString() };
  const d = decide(input({ state, session: session({ status_detail: "finished" }) }));
  assert.equal(d.kind, "wait");
  assert.match(d.reason, /cooldown/);
});

test("kick limit escalates", () => {
  const state = { ...emptyTargetState(), kicks: 5, lastKickAt: new Date(NOW - 120 * MIN).toISOString() };
  const d = decide(input({ state, session: session({ status_detail: "finished" }) }));
  assert.equal(d.kind, "escalate");
  assert.match(d.reason, /maxKicks=5/);
});

test("suspended by inactivity is kicked, by user is left alone, by quota escalates", () => {
  assert.equal(decide(input({ session: session({ status: "suspended", status_detail: "inactivity" }) })).kind, "kick");
  assert.equal(decide(input({ session: session({ status: "suspended", status_detail: "user_request" }) })).kind, "wait");
  assert.equal(decide(input({ session: session({ status: "suspended", status_detail: "out_of_credits" }) })).kind, "escalate");
});

test("ended session escalates by default, creates when configured", () => {
  const ended = session({ status: "exit", status_detail: null, updated_at: sec(NOW) });
  assert.equal(decide(input({ session: ended })).kind, "escalate");
  const policy = { ...makeTarget().policy, onSessionEnded: "create" as const };
  assert.equal(decide(input({ session: ended, policy })).kind, "create");
  assert.equal(decide(input({ session: null, policy })).kind, "create");
  assert.equal(decide(input({ session: ended, policy, sessionPinned: true })).kind, "escalate");
  const state = { ...emptyTargetState(), sessionsCreated: 3 };
  assert.equal(decide(input({ session: ended, policy, state })).kind, "escalate");
});

test("starting session waits", () => {
  assert.equal(decide(input({ session: session({ status: "claimed", status_detail: null }) })).kind, "wait");
});
