import { exec } from "node:child_process";
import { createHash } from "node:crypto";
import type { Check, Target } from "./config.ts";
import type { DevinMessage, DevinSession } from "./devin/client.ts";
import { type GitHubApi, type PullRequest, parsePrUrls } from "./github/client.ts";
import { type GoalVerdict, type LlmApi, MAX_EVIDENCE_CHARS } from "./llm/llm.ts";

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
  /** Reuses LLM verdicts while their input is unchanged (e.g. no new session messages). */
  verdictCache?: VerdictCache;
}

export interface VerdictCache {
  get(key: string): GoalVerdict | undefined;
  set(key: string, verdict: GoalVerdict): void;
}

/** Ask the LLM, or reuse the cached verdict for identical input. */
async function cachedVerdict(
  deps: CheckDeps,
  input: unknown,
  ask: () => Promise<GoalVerdict>,
): Promise<{ verdict: GoalVerdict; cached: boolean }> {
  const key = createHash("sha256").update(JSON.stringify(input)).digest("hex").slice(0, 24);
  const hit = deps.verdictCache?.get(key);
  if (hit) return { verdict: hit, cached: true };
  const verdict = await ask();
  deps.verdictCache?.set(key, verdict);
  return { verdict, cached: false };
}

export interface CheckContext {
  target: Target;
  session: DevinSession | null;
  /** Session transcript (oldest first); used as evidence for LLM checks. */
  messages: DevinMessage[];
}

/**
 * Evaluate a target's goal. Deterministic checks run first; LLM checks
 * (`llm`, `session`) run only if all of them pass. With no checks
 * configured, a single `session` check judges the session conversation.
 */
export async function evaluateGoal(ctx: CheckContext, deps: CheckDeps): Promise<GoalResult> {
  const checks: Check[] =
    ctx.target.goal.checks.length > 0 ? ctx.target.goal.checks : [{ type: "session", recentMessages: 30 }];
  const isLlm = (c: Check) => c.type === "llm" || c.type === "session";
  const deterministic = checks.filter((c) => !isLlm(c));
  const llmChecks = checks.filter(isLlm);

  const prCache = new Map<string, Promise<PullRequest | null>>();
  const getPull: GetPull = (repo, n) => {
    const key = `${repo.toLowerCase()}#${n}`;
    let p = prCache.get(key);
    if (!p) {
      p = deps.github.getPull(repo, n);
      prCache.set(key, p);
    }
    return p;
  };

  const results: CheckResult[] = [];
  for (const check of deterministic) {
    results.push(await runDeterministic(check, ctx, deps, getPull));
  }

  const allPassed = results.every((r) => r.passed === true);
  for (const check of llmChecks) {
    if (check.type === "session") {
      const label = check.criterion ? `session: ${oneLine(check.criterion, 70)}` : "session: Devin finished with nothing left to do";
      if (!allPassed) {
        results.push({ label, passed: null, detail: "skipped until the other checks pass" });
        continue;
      }
      results.push(await runSessionCheck(check, label, ctx, deps));
      continue;
    }
    if (check.type !== "llm") continue;
    const criterion = check.criterion ?? ctx.target.goal.description ?? "The task given in the session is complete.";
    const label = `llm: ${oneLine(criterion, 80)}`;
    if (!allPassed) {
      results.push({ label, passed: null, detail: "skipped until the other checks pass" });
      continue;
    }
    const evidence = await buildEvidence(ctx, deps, getPull, results);
    const input = {
      goal: ctx.target.goal.description ?? "The task given in the session's initial instructions.",
      criterion,
      evidence,
      conversationId: conversationId(ctx, "judge"),
    };
    const { verdict, cached } = await cachedVerdict(deps, ["llm", input], () => deps.llm.judgeGoal(input));
    results.push({ label, passed: verdict.met, detail: `${verdict.reason}${cached ? " (cached)" : ""}` });
  }

  return { met: results.every((r) => r.passed === true), results };
}

/** Statuses in which the agent is still busy; judging its conversation then is pointless. */
const BUSY = new Set(["new", "claimed", "resuming"]);

async function runSessionCheck(
  check: Extract<Check, { type: "session" }>,
  label: string,
  ctx: CheckContext,
  deps: CheckDeps,
): Promise<CheckResult> {
  const s = ctx.session;
  if (!s) return { label, passed: false, detail: "no Devin session" };
  if (BUSY.has(s.status) || (s.status === "running" && (s.status_detail ?? "working") === "working")) {
    return { label, passed: null, detail: "Devin is still working; judged once it stops" };
  }
  if (ctx.messages.length === 0) return { label, passed: false, detail: "the session has no messages yet" };

  const input = {
    goal: ctx.target.goal.description,
    criterion: check.criterion,
    status: `${s.status}/${s.status_detail ?? "-"}`,
    transcript: formatTranscript(ctx.messages, check.recentMessages),
    conversationId: conversationId(ctx, "session"),
  };
  // The status is left out of the cache key: suspension after inactivity alone does not change the verdict.
  const { verdict, cached } = await cachedVerdict(
    deps,
    ["session", { ...input, status: undefined }],
    () => deps.llm.judgeSession(input),
  );
  return { label, passed: verdict.met, detail: `${verdict.reason}${cached ? " (cached)" : ""}` };
}

/** First instruction plus the most recent messages, labeled and time-stamped. */
export function formatTranscript(messages: DevinMessage[], recent: number): string {
  const fmt = (m: DevinMessage) => {
    const who =
      m.source === "devin" ? "Devin" : m.message.startsWith("[aikicker]") ? "aikicker" : (m.username ?? "User");
    const at = new Date((m.created_at > 1e12 ? m.created_at : m.created_at * 1000)).toISOString();
    return `--- ${who} @ ${at}\n${m.message}`;
  };
  const firstUser = messages.findIndex((m) => m.source !== "devin");
  const tailStart = Math.max(0, messages.length - recent);
  const parts: string[] = [];
  if (firstUser !== -1 && firstUser < tailStart) {
    parts.push("[initial instructions]", fmt(messages[firstUser]!));
    const omitted = tailStart - firstUser - 1;
    if (omitted > 0) parts.push(`[${omitted} message(s) omitted]`);
  }
  parts.push(...messages.slice(tailStart).map(fmt));
  const text = parts.join("\n\n");
  return text.length <= MAX_EVIDENCE_CHARS
    ? text
    : `[transcript truncated to the last ${MAX_EVIDENCE_CHARS} characters]\n${text.slice(-MAX_EVIDENCE_CHARS)}`;
}

type GetPull = (repo: string, n: number) => Promise<PullRequest | null>;

/** A PR together with the repository it belongs to. */
interface RepoPull {
  repo: string;
  pr: PullRequest;
}

async function runDeterministic(check: Check, ctx: CheckContext, deps: CheckDeps, getPull: GetPull): Promise<CheckResult> {
  switch (check.type) {
    case "pr": {
      const label = `pr${check.repo ? ` (${check.repo})` : ""}: ${check.state}`;
      const resolved = await resolvePrs(check.repo, check.number, ctx, getPull);
      if (typeof resolved === "string") return { label, passed: false, detail: resolved };
      const bad: string[] = [];
      const good: string[] = [];
      for (const { repo, pr } of resolved) {
        const ref = prRef(repo, pr);
        if (check.state === "merged") {
          if (pr.merged) good.push(`${ref} is merged`);
          else bad.push(`${ref} is ${pr.state}, not merged (${pr.html_url})`);
        } else if (pr.state === "open" || pr.merged) {
          good.push(`${ref} is ${pr.merged ? "merged" : "open"}`);
        } else {
          bad.push(`${ref} was closed without merging (${pr.html_url})`);
        }
      }
      return bad.length > 0 ? { label, passed: false, detail: bad.join("; ") } : { label, passed: true, detail: good.join("; ") };
    }
    case "ci": {
      const scope = check.repo ? ` (${check.repo})` : "";
      const label = check.required.length > 0 ? `ci${scope}: ${check.required.join(", ")}` : `ci${scope}: all checks green`;
      const resolved = await resolvePrs(check.repo, check.number, ctx, getPull);
      if (typeof resolved === "string") return { label, passed: false, detail: resolved };
      const bad: string[] = [];
      const good: string[] = [];
      for (const { repo, pr } of resolved) {
        const r = await ciStatus(repo, pr, check.required, deps);
        (r.passed ? good : bad).push(r.detail);
      }
      return bad.length > 0 ? { label, passed: false, detail: bad.join("; ") } : { label, passed: true, detail: good.join("; ") };
    }
    case "file": {
      // Config validation guarantees `repo` is set when the target has several repos.
      const repo = check.repo ?? ctx.target.repos[0]!;
      const where = `${ctx.target.repos.length > 1 ? `${repo}:` : ""}${check.path}${check.ref ? `@${check.ref}` : ""}`;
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
    case "session":
      throw new Error("unreachable: LLM checks are evaluated separately");
  }
}

async function ciStatus(
  repo: string,
  pr: PullRequest,
  required: string[],
  deps: CheckDeps,
): Promise<{ passed: boolean; detail: string }> {
  const ref = prRef(repo, pr);
  const runs = await deps.github.listChecks(repo, pr.head.sha);
  const relevant = required.length > 0 ? runs.filter((r) => required.includes(r.name)) : runs;
  const missing = required.filter((name) => !runs.some((r) => r.name === name));
  if (missing.length > 0) return { passed: false, detail: `missing checks on ${ref}: ${missing.join(", ")}` };
  if (relevant.length === 0) return { passed: false, detail: `no CI checks reported on ${ref}` };
  const failed = relevant.filter(
    (r) => r.status === "completed" && !["success", "neutral", "skipped"].includes(r.conclusion ?? ""),
  );
  if (failed.length > 0) {
    return { passed: false, detail: `failing on ${ref}: ${failed.map((r) => `${r.name} (${r.conclusion})`).join(", ")}` };
  }
  const pending = relevant.filter((r) => r.status !== "completed");
  if (pending.length > 0) return { passed: false, detail: `still running on ${ref}: ${pending.map((r) => r.name).join(", ")}` };
  return { passed: true, detail: `${relevant.length} check(s) green on ${ref}` };
}

/**
 * PRs a pr/ci check refers to.
 * - `number`: that PR (in `repo`, or the target's only repo).
 * - `repo`: the newest PR the session reported in that repo.
 * - neither: the newest reported PR in each target repo that has one.
 * PRs in repositories outside the target are ignored.
 */
async function resolvePrs(
  repo: string | undefined,
  number: number | undefined,
  ctx: CheckContext,
  getPull: GetPull,
): Promise<RepoPull[] | string> {
  if (number !== undefined) {
    const r = repo ?? ctx.target.repos[0]!;
    const pr = await getPull(r, number);
    return pr ? [{ repo: r, pr }] : `PR #${number} not found in ${r}`;
  }

  const repos = repo ? [repo] : ctx.target.repos;
  const reported = reportedPrNumbers(ctx);
  const out: RepoPull[] = [];
  const notFound: string[] = [];
  for (const r of repos) {
    const numbers = reported.get(r.toLowerCase()) ?? [];
    if (numbers.length === 0) continue;
    const n = Math.max(...numbers);
    const pr = await getPull(r, n);
    if (pr) out.push({ repo: r, pr });
    else notFound.push(`PR #${n} not found in ${r}`);
  }
  if (notFound.length > 0) return notFound.join("; ");
  if (out.length === 0) {
    return `no pull request for ${repos.join(", ")} reported by the Devin session yet`;
  }
  return out;
}

/** PR numbers reported on the session, keyed by lower-cased `owner/repo`. */
function reportedPrNumbers(ctx: CheckContext): Map<string, number[]> {
  const urls = ctx.session?.pull_requests.map((p) => p.pr_url) ?? [];
  const map = new Map<string, number[]>();
  for (const { repo, number } of parsePrUrls(urls)) {
    const key = repo.toLowerCase();
    map.set(key, [...(map.get(key) ?? []), number]);
  }
  return map;
}

/** Stable per target + session + purpose, as OpenCode Go expects for `x-opencode-session`. */
export function conversationId(ctx: { target: { name: string }; session: { session_id: string } | null }, purpose: string): string {
  return `aikicker-${ctx.target.name}-${ctx.session?.session_id ?? "nosession"}-${purpose}`;
}

function prRef(repo: string, pr: PullRequest): string {
  return `${repo}#${pr.number}`;
}

async function buildEvidence(
  ctx: CheckContext,
  deps: CheckDeps,
  getPull: GetPull,
  results: CheckResult[],
): Promise<string> {
  const parts: string[] = [];
  parts.push(`Repositories in scope: ${ctx.target.repos.join(", ")}`);
  if (results.length > 0) {
    parts.push(`Automated checks:\n${results.map((r) => `- [${r.passed ? "PASS" : "FAIL"}] ${r.label}: ${r.detail}`).join("\n")}`);
  }
  if (ctx.session) {
    parts.push(`Devin session status: ${ctx.session.status}/${ctx.session.status_detail ?? "-"}`);
    if (ctx.session.structured_output) {
      parts.push(`Devin structured output:\n${JSON.stringify(ctx.session.structured_output, null, 2)}`);
    }
  }

  const resolved = await resolvePrs(undefined, undefined, ctx, getPull);
  if (typeof resolved === "string") {
    parts.push(`Pull requests: ${resolved}`);
  } else {
    for (const { repo, pr } of resolved) {
      parts.push(
        `Pull request ${prRef(repo, pr)} (${pr.merged ? "merged" : pr.state}) ${pr.html_url}\nTitle: ${pr.title}\nBase: ${pr.base.ref}\n\n${pr.body ?? ""}`,
      );
      const files = await deps.github.listPullFiles(repo, pr.number);
      parts.push(
        `Changed files in ${prRef(repo, pr)}:\n${files.map((f) => `- ${f.status} ${f.filename} (+${f.additions}/-${f.deletions})`).join("\n")}`,
      );
      parts.push(
        `Diff of ${prRef(repo, pr)}:\n${files.map((f) => `--- ${f.filename}\n${f.patch ?? "(binary or too large)"}`).join("\n\n")}`,
      );
    }
  }
  const known = new Set(ctx.target.repos.map((r) => r.toLowerCase()));
  const outside = parsePrUrls(ctx.session?.pull_requests.map((p) => p.pr_url) ?? []).filter(
    (p) => !known.has(p.repo.toLowerCase()),
  );
  if (outside.length > 0) {
    parts.push(
      `The session also reported PRs in repositories outside the target's scope (not evaluated): ${outside.map((p) => `${p.repo}#${p.number}`).join(", ")}`,
    );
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
