import assert from "node:assert/strict";
import { test } from "node:test";
import { parseConfig } from "../src/config.ts";
import { DevinClient } from "../src/devin/client.ts";
import { discoverTargets, sessionRepos } from "../src/discover.ts";
import { runOnce, type RunnerDeps } from "../src/engine/runner.ts";
import { emptyState, emptyTargetState } from "../src/state.ts";
import { FakeDevin, FakeGitHub, FakeLlm, FakeNotifier, NOW, okRunner, sec, session } from "./helpers.ts";

const env = { DEVIN_ORG_ID: "org-test" };
const pr = (repo: string, n: number) => ({ pr_url: `https://github.com/${repo}/pull/${n}`, pr_state: "open" });

function config(extra: Record<string, unknown> = {}) {
  return parseConfig(
    {
      version: 1,
      defaults: { policy: { keepAlive: true, stallMinutes: 60 } },
      discover: [{ titlePrefix: "[yolo]", repos: ["acme/svai", "acme/ovelo"] }],
      ...extra,
    },
    env,
  );
}

const yolo = (id: string, title: string | null, repos: string[], created = 1) =>
  session({ session_id: id, title, tags: [], created_at: created, pull_requests: repos.map((r, i) => pr(r, i + 1)) });

test("config: discover alone is enough; at least one condition and no create policy", () => {
  assert.equal(config().targets.length, 0);
  assert.equal(config().discover[0]!.policy.keepAlive, true);
  assert.throws(() => parseConfig({ version: 1 }, env), /Nothing to watch/);
  assert.throws(() => parseConfig({ version: 1, discover: [{}] }, env), /titlePrefix/);
  assert.throws(
    () => parseConfig({ version: 1, discover: [{ titlePrefix: "x", policy: { onSessionEnded: "create" } }] }, env),
    /not supported/,
  );
});

test("sessionRepos takes the repositories from the PR URLs", () => {
  const s = yolo("a", "t", ["acme/web", "acme/api", "ACME/web"]);
  assert.deepEqual(sessionRepos(s), ["acme/api", "acme/web"]);
});

test("matches title prefix and any of the repos; names come from the title", () => {
  const sessions = [
    yolo("s1", "[yolo]svai1", ["acme/svai", "acme/lunaplay"]),
    yolo("s2", "[yolo]ovelo2", ["acme/ovelo", "acme/apkrun"]),
    yolo("s3", "[yolo]other", ["acme/other"]), // repo does not match
    yolo("s4", "svai manual", ["acme/svai"]), // title does not match
    yolo("s5", "[YOLO]svai", ["acme/svai"]), // prefix is case-sensitive
    yolo("s6", "[yolo]fresh", []), // no PR yet: repos unknown
    { ...yolo("s7", "[yolo]old", ["acme/svai"]), is_archived: true },
  ];
  const targets = discoverTargets(config(), sessions, emptyState());
  assert.deepEqual(
    targets.map((t) => [t.name, t.devin.sessionId, t.repos]),
    [
      ["svai1", "s1", ["acme/lunaplay", "acme/svai"]],
      ["ovelo2", "s2", ["acme/apkrun", "acme/ovelo"]],
    ],
  );
  assert.equal(targets[0]!.policy.keepAlive, true);
});

test("names are stable: state names are reused, collisions get the session ID", () => {
  const state = emptyState();
  state.targets["old"] = { ...emptyTargetState(), sessionId: "s1", lastCheckedAt: "2026-11-01T00:00:00Z" };
  state.targets["svai"] = { ...emptyTargetState(), sessionId: "s1", lastCheckedAt: "2026-12-01T00:00:00Z" };
  const sessions = [
    yolo("s1", "[yolo]renamed", ["acme/svai"], 1),
    yolo("s2-aaaaaaaaaa", "[yolo]dup", ["acme/svai"], 2),
    yolo("s3-bbbbbbbbbb", "[yolo]dup", ["acme/ovelo"], 3),
    yolo("s4", "[yolo]static", ["acme/svai"], 4),
    yolo("s5", "[yolo]pinned", ["acme/svai"], 5),
  ];
  const cfg = config({ targets: [{ name: "static", repo: "acme/x" }, { name: "p", repo: "acme/svai", devin: { sessionId: "s5" } }] });
  const names = discoverTargets(cfg, sessions, state).map((t) => t.name);
  assert.deepEqual(names, ["svai", "dup", "dup-s3-bbbbb", "static-s4"]);
});

test("runOnce kicks a stopped discovered session and leaves the others alone", async () => {
  const devin = new FakeDevin(null);
  devin.all = [
    { ...yolo("s1", "[yolo]svai1", ["acme/svai"]), status: "suspended", status_detail: "inactivity" },
    yolo("s2", "[yolo]other", ["acme/other"]),
  ];
  devin.messages = [{ event_id: "1", source: "devin", message: "pausing", created_at: sec(NOW) - 7200 }];
  const llm = new FakeLlm();
  const logs: string[] = [];
  const deps: RunnerDeps = {
    devin,
    llm,
    notifier: new FakeNotifier(),
    github: new FakeGitHub(),
    runCommand: okRunner,
    log: (m) => logs.push(m),
    now: () => NOW,
  };
  const state = emptyState();
  const outcomes = await runOnce(config(), state, deps);
  assert.deepEqual(outcomes.map((o) => [o.target, o.action]), [["svai1", "kick"]]);
  assert.equal(devin.sent[0]!.sessionId, "s1");
  assert.equal(state.targets["svai1"]!.sessionId, "s1");
  assert.ok(logs.some((l) => l.includes("discovered 1 session(s): svai1")));
});

test("runOnce reports a discovery failure and still processes static targets", async () => {
  const devin = new FakeDevin(session({ session_id: "fixed" }));
  devin.listSessions = async () => {
    throw new Error("boom");
  };
  const deps: RunnerDeps = {
    devin,
    llm: new FakeLlm(),
    notifier: new FakeNotifier(),
    github: new FakeGitHub(),
    runCommand: okRunner,
    log: () => {},
    now: () => NOW,
  };
  const cfg = config({ targets: [{ name: "static", repo: "acme/x", devin: { sessionId: "fixed" } }] });
  const outcomes = await runOnce(cfg, emptyState(), deps);
  assert.deepEqual(outcomes.map((o) => [o.target, o.action]), [["discover", "error"], ["static", "wait"]]);
});

test("DevinClient.listSessions pages through non-archived sessions", async () => {
  const urls: string[] = [];
  const page = (items: unknown[], next?: string) => ({ items, has_next_page: Boolean(next), end_cursor: next });
  const s = (id: string, created: number, archived = false) => ({ ...yolo(id, "t", [], created), is_archived: archived });
  const impl = (async (input: string | URL | Request) => {
    const url = String(input);
    urls.push(url);
    const body = url.includes("after=c1") ? page([s("b", 2), s("x", 3, true)]) : page([s("a", 1)], "c1");
    return new Response(JSON.stringify(body), { status: 200 });
  }) as typeof fetch;
  const c = new DevinClient({ baseUrl: "https://api.devin.ai", orgId: "org-1", apiKey: "k", fetch: impl });
  assert.deepEqual((await c.listSessions()).map((x) => x.session_id), ["b", "a"]);
  assert.equal(new URL(urls[0]!).searchParams.get("is_archived"), "false");
  assert.equal(urls.length, 2);
});
