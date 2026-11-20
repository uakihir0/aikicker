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
  assert.equal(cfg.llm.model, "claude-opus-5-5");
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
