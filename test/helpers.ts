import { parseConfig, type Config, type Target } from "../src/config.ts";
import type { CheckDeps, CommandRunner } from "../src/checks.ts";
import type { CreateSessionInput, DevinApi, DevinMessage, DevinSession } from "../src/devin/client.ts";
import type { CheckRun, GitHubApi, PullFile, PullRequest } from "../src/github/client.ts";
import type { GoalJudgeInput, GoalVerdict, LlmApi, SessionJudgeInput, Triage, TriageInput } from "../src/llm/llm.ts";
import type { EscalationNotice, HumanReply, Notifier, OpenedEscalation } from "../src/notify/notifier.ts";

export const NOW = Date.parse("2026-11-20T12:00:00Z");
export const sec = (ms: number) => Math.floor(ms / 1000);

export function makeConfig(targets: unknown[], extra: Record<string, unknown> = {}): Config {
  return parseConfig({ version: 1, devin: { orgId: "org-test" }, targets, ...extra }, {});
}

export function makeTarget(overrides: Record<string, unknown> = {}): Target {
  return makeConfig([
    { name: "t1", repo: "acme/app", goal: { description: "Do the thing", checks: [{ type: "pr", state: "merged" }] }, ...overrides },
  ]).targets[0]!;
}

export function session(overrides: Partial<DevinSession> = {}): DevinSession {
  return {
    session_id: "devin-1",
    url: "https://app.devin.ai/sessions/1",
    status: "running",
    status_detail: "working",
    tags: ["aikicker:t1"],
    created_at: sec(NOW) - 3600,
    updated_at: sec(NOW) - 60,
    acus_consumed: 1,
    pull_requests: [],
    ...overrides,
  };
}

export class FakeDevin implements DevinApi {
  current: DevinSession | null;
  messages: DevinMessage[] = [];
  /** Sessions returned by listSessions (discovery). */
  all: DevinSession[] = [];
  sent: { sessionId: string; message: string }[] = [];
  created: CreateSessionInput[] = [];
  constructor(s: DevinSession | null) {
    this.current = s;
  }
  async getSession(id: string) {
    if (this.current?.session_id === id) return this.current;
    return this.all.find((s) => s.session_id === id) ?? null;
  }
  async listSessions() {
    return this.all;
  }
  async findLatestSession() {
    return this.current;
  }
  async listMessages() {
    return this.messages;
  }
  async sendMessage(sessionId: string, message: string) {
    this.sent.push({ sessionId, message });
  }
  async createSession(input: CreateSessionInput) {
    this.created.push(input);
    this.current = session({ session_id: `devin-new-${this.created.length}`, status: "new", status_detail: null });
    return this.current;
  }
}

export class FakeGitHub implements GitHubApi {
  pulls = new Map<number, PullRequest>();
  checks = new Map<string, CheckRun[]>();
  files = new Map<string, string>();
  pullFiles: PullFile[] = [];
  async getPull(_repo: string, n: number) {
    return this.pulls.get(n) ?? null;
  }
  async listPullFiles() {
    return this.pullFiles;
  }
  async listChecks(_repo: string, sha: string) {
    return this.checks.get(sha) ?? [];
  }
  async getFile(_repo: string, path: string, ref?: string) {
    return this.files.get(`${path}@${ref ?? ""}`) ?? this.files.get(path) ?? null;
  }
}

export function pull(n: number, overrides: Partial<PullRequest> = {}): PullRequest {
  return {
    number: n,
    html_url: `https://github.com/acme/app/pull/${n}`,
    state: "open",
    merged: false,
    title: "PR",
    body: null,
    head: { sha: `sha${n}`, ref: "feature" },
    base: { ref: "main" },
    ...overrides,
  };
}

export class FakeLlm implements LlmApi {
  verdict: GoalVerdict = { met: true, reason: "looks good" };
  triage: Triage = { needs_human: false, reason: "just asking to proceed", question_for_human: "", message_to_agent: "Go ahead." };
  judgeCalls: GoalJudgeInput[] = [];
  triageCalls: TriageInput[] = [];
  async judgeGoal(input: GoalJudgeInput) {
    this.judgeCalls.push(input);
    return this.verdict;
  }
  sessionVerdict: GoalVerdict = { met: false, reason: "phase 2 still pending" };
  sessionCalls: SessionJudgeInput[] = [];
  async judgeSession(input: SessionJudgeInput) {
    this.sessionCalls.push(input);
    return this.sessionVerdict;
  }
  async triageWaiting(input: TriageInput) {
    this.triageCalls.push(input);
    return this.triage;
  }
}

export class FakeNotifier implements Notifier {
  readonly canReceiveReplies = true;
  opened: EscalationNotice[] = [];
  posts: { threadId: string; text: string }[] = [];
  announcements: string[] = [];
  replies: HumanReply[] = [];
  async openEscalation(n: EscalationNotice): Promise<OpenedEscalation> {
    this.opened.push(n);
    return { threadId: `thread-${this.opened.length}` };
  }
  async fetchReplies(_threadId: string, afterId: string | undefined) {
    return this.replies.filter((r) => afterId === undefined || BigInt(r.id) > BigInt(afterId));
  }
  async postToThread(threadId: string, text: string) {
    this.posts.push({ threadId, text });
  }
  async announce(text: string) {
    this.announcements.push(text);
  }
}

export const okRunner: CommandRunner = async () => ({ exitCode: 0, output: "" });

export function checkDeps(github = new FakeGitHub(), llm = new FakeLlm(), runCommand = okRunner): CheckDeps {
  return { github, llm, runCommand };
}
