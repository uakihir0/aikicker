import { exec } from "node:child_process";
import type { Check, Target } from "./config.ts";
import type { DevinMessage, DevinSession } from "./devin/client.ts";
import { type GitHubApi, type PullRequest, prNumbersForRepo } from "./github/client.ts";
import { type LlmApi, MAX_EVIDENCE_CHARS } from "./llm/claude.ts";

export interface CheckResult {
  label: string;
  /** null = not evaluated (skipped because an earlier check failed). */
  passed: boolean | null;
  detail: string;
}

export interface GoalResult {
  met: boolean;
  results: CheckResult[];
}

export interface CommandResult {
  exitCode: number;
  output: string;
}

export type CommandRunner = (cmd: string, opts: { cwd?: string; timeoutMs: number }) => Promise<CommandResult>;

export interface CheckDeps {
  github: GitHubApi;
  llm: LlmApi;
  runCommand: CommandRunner;
}

export interface CheckContext {
  target: Target;
  session: DevinSession | null;
  /** Session transcript (oldest first); used as evidence for LLM checks. */
  messages: DevinMessage[];
}

/**
 * Evaluate a target's goal. Deterministic checks run first; LLM checks run
 * only if all of them pass. With no checks configured, the goal description
 * itself is judged by the LLM.
 */
export async function evaluateGoal(ctx: CheckContext, deps: CheckDeps): Promise<GoalResult> {
  const checks: Check[] = ctx.target.goal.checks.length > 0 ? ctx.target.goal.checks : [{ type: "llm" }];
  const deterministic = checks.filter((c) => c.type !== "llm");
  const llmChecks = checks.filter((c) => c.type === "llm");

  const prCache = new Map<number, Promise<PullRequest | null>>();
  const getPull = (n: number) => {
    let p = prCache.get(n);
    if (!p) {
      p = deps.github.getPull(ctx.target.repo, n);
      prCache.set(n, p);
    }
    return p;
  };

  const results: CheckResult[] = [];
  for (const check of deterministic) {
    results.push(await runDeterministic(check, ctx, deps, getPull));
  }

  const allPassed = results.every((r) => r.passed === true);
  for (const check of llmChecks) {
    if (check.type !== "llm") continue;
    const criterion = check.criterion ?? ctx.target.goal.description;
    const label = `llm: ${oneLine(criterion, 80)}`;
    if (!allPassed) {
      results.push({ label, passed: null, detail: "skipped until the other checks pass" });
      continue;
    }
    const evidence = await buildEvidence(ctx, deps, getPull, results);
    const verdict = await deps.llm.judgeGoal({ goal: ctx.target.goal.description, criterion, evidence });
    results.push({ label, passed: verdict.met, detail: verdict.reason });
  }

  return { met: results.every((r) => r.passed === true), results };
}

async function runDeterministic(
  check: Check,
  ctx: CheckContext,
  deps: CheckDeps,
  getPull: (n: number) => Promise<PullRequest | null>,
): Promise<CheckResult> {
  const { repo } = ctx.target;
  switch (check.type) {
    case "pr": {
      const label = `pr: ${check.state}`;
      const pr = await resolvePr(check.number, ctx, getPull);
      if (typeof pr === "string") return { label, passed: false, detail: pr };
      if (check.state === "merged") {
        return pr.merged
          ? { label, passed: true, detail: `PR #${pr.number} is merged` }
          : { label, passed: false, detail: `PR #${pr.number} is ${pr.state}, not merged (${pr.html_url})` };
      }
      return pr.state === "open" || pr.merged
        ? { label, passed: true, detail: `PR #${pr.number} is ${pr.merged ? "merged" : "open"}` }
        : { label, passed: false, detail: `PR #${pr.number} was closed without merging (${pr.html_url})` };
    }
    case "ci": {
      const label = check.required.length > 0 ? `ci: ${check.required.join(", ")}` : "ci: all checks green";
      const pr = await resolvePr(check.number, ctx, getPull);
      if (typeof pr === "string") return { label, passed: false, detail: pr };
      const runs = await deps.github.listChecks(repo, pr.head.sha);
      const relevant = check.required.length > 0 ? runs.filter((r) => check.required.includes(r.name)) : runs;
      const missing = check.required.filter((name) => !runs.some((r) => r.name === name));
      if (missing.length > 0) {
        return { label, passed: false, detail: `missing checks on PR #${pr.number}: ${missing.join(", ")}` };
      }
      if (relevant.length === 0) return { label, passed: false, detail: `no CI checks reported on PR #${pr.number}` };
      const pending = relevant.filter((r) => r.status !== "completed");
      const failed = relevant.filter(
        (r) => r.status === "completed" && !["success", "neutral", "skipped"].includes(r.conclusion ?? ""),
      );
      if (failed.length > 0) {
        return {
          label,
          passed: false,
          detail: `failing on PR #${pr.number}: ${failed.map((r) => `${r.name} (${r.conclusion})`).join(", ")}`,
        };
      }
      if (pending.length > 0) {
        return { label, passed: false, detail: `still running on PR #${pr.number}: ${pending.map((r) => r.name).join(", ")}` };
      }
      return { label, passed: true, detail: `${relevant.length} check(s) green on PR #${pr.number}` };
    }
    case "file": {
      const where = `${check.path}${check.ref ? `@${check.ref}` : ""}`;
      const label = `file: ${where}`;
      const content = await deps.github.getFile(repo, check.path, check.ref);
      if (!check.exists) {
        return content === null
          ? { label, passed: true, detail: `${where} is absent` }
          : { label, passed: false, detail: `${where} should not exist` };
      }
      if (content === null) return { label, passed: false, detail: `${where} does not exist` };
      if (check.contains !== undefined && !content.includes(check.contains)) {
        return { label, passed: false, detail: `${where} does not contain ${JSON.stringify(check.contains)}` };
      }
      if (check.matches !== undefined && !new RegExp(check.matches, "m").test(content)) {
        return { label, passed: false, detail: `${where} does not match /${check.matches}/` };
      }
      return { label, passed: true, detail: `${where} satisfies the check` };
    }
    case "command": {
      const label = `command: ${oneLine(check.run, 60)}`;
      const res = await deps.runCommand(check.run, { cwd: check.cwd, timeoutMs: check.timeoutSeconds * 1000 });
      const tail = res.output.trim().split("\n").slice(-20).join("\n");
      return res.exitCode === 0
        ? { label, passed: true, detail: "exited with 0" }
        : { label, passed: false, detail: `exited with ${res.exitCode}${tail ? `:\n${tail}` : ""}` };
    }
    case "llm":
      throw new Error("unreachable: llm checks are evaluated separately");
  }
}

/** The PR a check refers to: explicit number, else the newest PR Devin reported for the repo. */
async function resolvePr(
  number: number | undefined,
  ctx: CheckContext,
  getPull: (n: number) => Promise<PullRequest | null>,
): Promise<PullRequest | string> {
  let n = number;
  if (n === undefined) {
    const urls = ctx.session?.pull_requests.map((p) => p.pr_url) ?? [];
    const numbers = prNumbersForRepo(ctx.target.repo, urls);
    if (numbers.length === 0) return `no pull request for ${ctx.target.repo} reported by the Devin session yet`;
    n = Math.max(...numbers);
  }
  const pr = await getPull(n);
  return pr ?? `PR #${n} not found in ${ctx.target.repo}`;
}

async function buildEvidence(
  ctx: CheckContext,
  deps: CheckDeps,
  getPull: (n: number) => Promise<PullRequest | null>,
  results: CheckResult[],
): Promise<string> {
  const parts: string[] = [];
  parts.push(`Repository: ${ctx.target.repo}`);
  if (results.length > 0) {
    parts.push(`Automated checks:\n${results.map((r) => `- [${r.passed ? "PASS" : "FAIL"}] ${r.label}: ${r.detail}`).join("\n")}`);
  }
  if (ctx.session) {
    parts.push(`Devin session status: ${ctx.session.status}/${ctx.session.status_detail ?? "-"}`);
    if (ctx.session.structured_output) {
      parts.push(`Devin structured output:\n${JSON.stringify(ctx.session.structured_output, null, 2)}`);
    }
  }

  const pr = await resolvePr(undefined, ctx, getPull);
  if (typeof pr !== "string") {
    parts.push(
      `Pull request #${pr.number} (${pr.merged ? "merged" : pr.state}) ${pr.html_url}\nTitle: ${pr.title}\nBase: ${pr.base.ref}\n\n${pr.body ?? ""}`,
    );
    const files = await deps.github.listPullFiles(ctx.target.repo, pr.number);
    parts.push(
      `Changed files:\n${files.map((f) => `- ${f.status} ${f.filename} (+${f.additions}/-${f.deletions})`).join("\n")}`,
    );
    parts.push(`Diff:\n${files.map((f) => `--- ${f.filename}\n${f.patch ?? "(binary or too large)"}`).join("\n\n")}`);
  } else {
    parts.push(`Pull request: ${pr}`);
  }

  const recent = ctx.messages.slice(-20);
  if (recent.length > 0) {
    parts.push(`Recent session messages:\n${recent.map((m) => `[${m.source}] ${m.message}`).join("\n\n")}`);
  }

  const text = parts.join("\n\n");
  if (text.length <= MAX_EVIDENCE_CHARS) return text;
  return `${text.slice(0, MAX_EVIDENCE_CHARS)}\n\n[evidence truncated: ${text.length - MAX_EVIDENCE_CHARS} more characters omitted]`;
}

/** Default command runner: run through the shell, capture combined output. */
export const shellRunner: CommandRunner = (cmd, opts) =>
  new Promise((resolve) => {
    exec(cmd, { cwd: opts.cwd, timeout: opts.timeoutMs, maxBuffer: 10 * 1024 * 1024 }, (err, stdout, stderr) => {
      const output = `${stdout}${stderr}`;
      if (!err) return resolve({ exitCode: 0, output });
      const code = typeof err.code === "number" ? err.code : 1;
      resolve({ exitCode: code, output: err.killed ? `${output}\n(timed out)` : output });
    });
  });

export function formatResults(results: CheckResult[]): string {
  return results
    .map((r) => `- [${r.passed === null ? "SKIP" : r.passed ? "PASS" : "FAIL"}] ${r.label}: ${r.detail}`)
    .join("\n");
}

function oneLine(s: string, max: number): string {
  const flat = s.replace(/\s+/g, " ").trim();
  return flat.length <= max ? flat : `${flat.slice(0, max - 1)}…`;
}
