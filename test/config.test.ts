import assert from "node:assert/strict";
import { test } from "node:test";
import { ConfigError, parseConfig } from "../src/config.ts";

const base = {
  version: 1,
  targets: [{ name: "a", repo: "o/r", goal: { description: "x" } }],
};

test("applies defaults and default tags", () => {
  const cfg = parseConfig(base, { DEVIN_ORG_ID: "org-env" });
  assert.equal(cfg.devin.orgId, "org-env");
  assert.equal(cfg.llm.provider, "opencode-go");
  assert.equal(cfg.llm.model, "deepseek-v4.1-flash");
  assert.equal(cfg.llm.baseUrl, "https://opencode.ai/inference/go/openai/v1");
  const t = cfg.targets[0]!;
  assert.deepEqual(t.devin.tags, ["aikicker:a"]);
  assert.equal(t.policy.maxKicks, 5);
  assert.equal(t.policy.onSessionEnded, "escalate");
  assert.deepEqual(t.goal.checks, []);
});

test("merges default policy with target overrides", () => {
  const cfg = parseConfig(
    {
      ...base,
      devin: { orgId: "org-1" },
      defaults: { policy: { maxKicks: 2, stallMinutes: 10 } },
      targets: [{ name: "a", repo: "o/r", goal: { description: "x" }, policy: { maxKicks: 7 } }],
    },
    {},
  );
  assert.equal(cfg.targets[0]!.policy.maxKicks, 7);
  assert.equal(cfg.targets[0]!.policy.stallMinutes, 10);
});

test("goal is optional, but create needs a description or prompt", () => {
  const env = { DEVIN_ORG_ID: "o" };
  assert.doesNotThrow(() => parseConfig({ ...base, targets: [{ name: "a", repo: "o/r" }] }, env));
  assert.throws(
    () => parseConfig({ ...base, targets: [{ name: "a", repo: "o/r", policy: { onSessionEnded: "create" } }] }, env),
    /needs goal.description or devin.prompt/,
  );
});

test("rejects missing org id, bad repo, duplicate names and bad regex", () => {
  assert.throws(() => parseConfig(base, {}), ConfigError);
  assert.throws(
    () => parseConfig({ ...base, targets: [{ name: "a", repo: "bad", goal: { description: "x" } }] }, { DEVIN_ORG_ID: "o" }),
    /owner\/repo/,
  );
  assert.throws(
    () => parseConfig({ ...base, targets: [base.targets[0], base.targets[0]] }, { DEVIN_ORG_ID: "o" }),
    /Duplicate target/,
  );
  assert.throws(
    () =>
      parseConfig(
        {
          ...base,
          targets: [{ name: "a", repo: "o/r", goal: { description: "x", checks: [{ type: "file", path: "p", matches: "(" }] } }],
        },
        { DEVIN_ORG_ID: "o" },
      ),
    /regular expression/,
  );
});

test("repo and repos are merged into a de-duplicated repos list", () => {
  const cfg = parseConfig(
    { ...base, targets: [{ name: "a", repo: "o/api", repos: ["o/web", "O/API"], goal: { description: "x" } }] },
    { DEVIN_ORG_ID: "o" },
  );
  assert.deepEqual(cfg.targets[0]!.repos, ["o/api", "o/web"]);
  assert.throws(() => parseConfig({ ...base, targets: [{ name: "a", goal: { description: "x" } }] }, { DEVIN_ORG_ID: "o" }), /repo/);
});

test("checks in multi-repo targets must name a known repo when ambiguous", () => {
  const multi = (checks: unknown[]) =>
    parseConfig({ ...base, targets: [{ name: "a", repos: ["o/api", "o/web"], goal: { description: "x", checks } }] }, { DEVIN_ORG_ID: "o" });
  assert.throws(() => multi([{ type: "file", path: "README.md" }]), /set `repo`/);
  assert.throws(() => multi([{ type: "pr", number: 3 }]), /`number` needs `repo`/);
  assert.throws(() => multi([{ type: "ci", repo: "o/other" }]), /not in the target's repos/);
  assert.doesNotThrow(() => multi([{ type: "pr" }, { type: "ci", repo: "o/web" }, { type: "file", repo: "o/api", path: "x" }]));
});
