import { type FetchLike, requestJson } from "../http.ts";

export interface PullRequest {
  number: number;
  html_url: string;
  state: "open" | "closed";
  merged: boolean;
  draft?: boolean;
  title: string;
  body: string | null;
  head: { sha: string; ref: string };
  base: { ref: string };
}

export interface CheckRun {
  name: string;
  status: "queued" | "in_progress" | "completed" | (string & {});
  conclusion: string | null;
}

export interface PullFile {
  filename: string;
  status: string;
  additions: number;
  deletions: number;
  patch?: string;
}

export interface GitHubApi {
  getPull(repo: string, number: number): Promise<PullRequest | null>;
  listPullFiles(repo: string, number: number): Promise<PullFile[]>;
  /** Check runs plus legacy commit statuses, normalized into CheckRun. */
  listChecks(repo: string, sha: string): Promise<CheckRun[]>;
  /** File content (UTF-8), or null when the file does not exist. */
  getFile(repo: string, path: string, ref?: string): Promise<string | null>;
}

export class GitHubClient implements GitHubApi {
  private readonly base: string;
  private readonly token: string | undefined;
  private readonly fetchImpl: FetchLike;

  constructor(opts: { token?: string; baseUrl?: string; fetch?: FetchLike }) {
    this.base = (opts.baseUrl ?? "https://api.github.com").replace(/\/$/, "");
    this.token = opts.token;
    this.fetchImpl = opts.fetch ?? fetch;
  }

  private headers(): Record<string, string> {
    const h: Record<string, string> = {
      accept: "application/vnd.github+json",
      "x-github-api-version": "2022-11-28",
      "user-agent": "aikicker",
    };
    if (this.token) h.authorization = `Bearer ${this.token}`;
    return h;
  }

  getPull(repo: string, number: number): Promise<PullRequest | null> {
    return requestJson<PullRequest>(this.fetchImpl, `${this.base}/repos/${repo}/pulls/${number}`, {
      headers: this.headers(),
      allow404: true,
    });
  }

  async listPullFiles(repo: string, number: number): Promise<PullFile[]> {
    const files: PullFile[] = [];
    for (let page = 1; page <= 10; page++) {
      const batch =
        (await requestJson<PullFile[]>(this.fetchImpl, `${this.base}/repos/${repo}/pulls/${number}/files`, {
          headers: this.headers(),
          query: { per_page: 100, page },
        })) ?? [];
      files.push(...batch);
      if (batch.length < 100) break;
    }
    return files;
  }

  async listChecks(repo: string, sha: string): Promise<CheckRun[]> {
    const runs: CheckRun[] = [];
    for (let page = 1; page <= 10; page++) {
      const res = await requestJson<{ check_runs: CheckRun[] }>(
        this.fetchImpl,
        `${this.base}/repos/${repo}/commits/${sha}/check-runs`,
        { headers: this.headers(), query: { per_page: 100, page, filter: "latest" } },
      );
      const batch = res?.check_runs ?? [];
      runs.push(...batch.map((r) => ({ name: r.name, status: r.status, conclusion: r.conclusion })));
      if (batch.length < 100) break;
    }
    const combined = await requestJson<{ statuses: { context: string; state: string }[] }>(
      this.fetchImpl,
      `${this.base}/repos/${repo}/commits/${sha}/status`,
      { headers: this.headers() },
    );
    for (const s of combined?.statuses ?? []) {
      runs.push({
        name: s.context,
        status: s.state === "pending" ? "in_progress" : "completed",
        conclusion: s.state === "pending" ? null : s.state === "success" ? "success" : "failure",
      });
    }
    return runs;
  }

  async getFile(repo: string, path: string, ref?: string): Promise<string | null> {
    const res = await requestJson<{ type: string; content?: string; encoding?: string }>(
      this.fetchImpl,
      `${this.base}/repos/${repo}/contents/${path.split("/").map(encodeURIComponent).join("/")}`,
      { headers: this.headers(), query: { ref }, allow404: true },
    );
    if (!res) return null;
    if (res.type !== "file") throw new Error(`${repo}:${path} is a ${res.type}, not a file`);
    if (res.encoding === "base64" && res.content !== undefined) {
      return Buffer.from(res.content, "base64").toString("utf8");
    }
    // Files over 1 MB come back without inline content; fetch the raw blob instead.
    const raw = await this.fetchImpl(
      `${this.base}/repos/${repo}/contents/${path.split("/").map(encodeURIComponent).join("/")}${ref ? `?ref=${encodeURIComponent(ref)}` : ""}`,
      { headers: { ...this.headers(), accept: "application/vnd.github.raw+json" } },
    );
    if (!raw.ok) throw new Error(`Failed to fetch raw content of ${repo}:${path}: HTTP ${raw.status}`);
    return raw.text();
  }
}

/** Parse GitHub PR URLs (as reported by Devin) into repository + number, de-duplicated. */
export function parsePrUrls(urls: string[]): { repo: string; number: number }[] {
  const seen = new Set<string>();
  const out: { repo: string; number: number }[] = [];
  for (const url of urls) {
    const m = /github\.com\/([^/]+\/[^/]+)\/pull\/(\d+)/.exec(url);
    if (!m) continue;
    const repo = m[1]!;
    const number = Number(m[2]);
    const key = `${repo.toLowerCase()}#${number}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ repo, number });
  }
  return out;
}
