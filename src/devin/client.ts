import { type FetchLike, requestJson } from "../http.ts";

/** Session status values of the Devin v3 API. */
export type SessionStatus = "new" | "claimed" | "running" | "exit" | "error" | "suspended" | "resuming";

export interface DevinPullRequest {
  pr_url: string;
  pr_state?: string | null;
}

export interface DevinSession {
  session_id: string;
  url: string;
  status: SessionStatus | (string & {});
  /**
   * When status is `running`: `working` | `waiting_for_user` | `waiting_for_approval` | `finished`.
   * When status is `suspended`: the reason, e.g. `inactivity`, `user_request`, `out_of_credits`.
   */
  status_detail?: string | null;
  title?: string | null;
  tags: string[];
  created_at: number;
  updated_at: number;
  is_archived?: boolean;
  acus_consumed: number;
  pull_requests: DevinPullRequest[];
  structured_output?: Record<string, unknown> | null;
}

export interface DevinMessage {
  event_id: string;
  source: "devin" | "user" | (string & {});
  message: string;
  created_at: number;
  username?: string | null;
}

interface Paginated<T> {
  items: T[];
  end_cursor?: string | null;
  has_next_page?: boolean;
}

export interface CreateSessionInput {
  prompt: string;
  title?: string;
  tags?: string[];
  repos?: string[];
  playbookId?: string;
  maxAcuLimit?: number;
}

/** Interface used by the engine; implemented by DevinClient and by test fakes. */
export interface DevinApi {
  getSession(sessionId: string): Promise<DevinSession | null>;
  findLatestSession(tags: string[]): Promise<DevinSession | null>;
  /** All non-archived sessions of the organization. */
  listSessions(): Promise<DevinSession[]>;
  listMessages(sessionId: string): Promise<DevinMessage[]>;
  sendMessage(sessionId: string, message: string): Promise<void>;
  createSession(input: CreateSessionInput): Promise<DevinSession>;
}

/** Thin client for the Devin v3 Organization API (service user `cog_` key). */
export class DevinClient implements DevinApi {
  private readonly base: string;
  private readonly apiKey: string;
  private readonly fetchImpl: FetchLike;

  constructor(opts: { baseUrl: string; orgId: string; apiKey: string; fetch?: FetchLike }) {
    this.base = `${opts.baseUrl.replace(/\/$/, "")}/v3/organizations/${encodeURIComponent(opts.orgId)}`;
    this.apiKey = opts.apiKey;
    this.fetchImpl = opts.fetch ?? fetch;
  }

  private headers() {
    return { authorization: `Bearer ${this.apiKey}` };
  }

  async getSession(sessionId: string): Promise<DevinSession | null> {
    return requestJson<DevinSession>(this.fetchImpl, `${this.base}/sessions/${encodeURIComponent(sessionId)}`, {
      headers: this.headers(),
      allow404: true,
    });
  }

  /** Newest non-archived session carrying all of `tags` (searches up to 5 pages). */
  async findLatestSession(tags: string[]): Promise<DevinSession | null> {
    const matches: DevinSession[] = [];
    let after: string | undefined;
    for (let i = 0; i < 5; i++) {
      const page = await requestJson<Paginated<DevinSession>>(this.fetchImpl, `${this.base}/sessions`, {
        headers: this.headers(),
        query: { tags, is_archived: false, first: 100, after },
      });
      // Filter client-side as well, in case the server ignores a filter.
      matches.push(...(page?.items ?? []).filter((s) => !s.is_archived && tags.every((t) => s.tags.includes(t))));
      if (matches.length > 0 || !page?.has_next_page || !page.end_cursor) break;
      after = page.end_cursor;
    }
    matches.sort((a, b) => b.created_at - a.created_at);
    return matches[0] ?? null;
  }

  /** All non-archived sessions (up to 10 pages of 100), newest first. */
  async listSessions(): Promise<DevinSession[]> {
    const all: DevinSession[] = [];
    let after: string | undefined;
    for (let i = 0; i < 10; i++) {
      const page = await requestJson<Paginated<DevinSession>>(this.fetchImpl, `${this.base}/sessions`, {
        headers: this.headers(),
        query: { is_archived: false, first: 100, after },
      });
      all.push(...(page?.items ?? []).filter((s) => !s.is_archived));
      if (!page?.has_next_page || !page.end_cursor) break;
      after = page.end_cursor;
    }
    all.sort((a, b) => b.created_at - a.created_at);
    return all;
  }

  /** All messages of a session in chronological order. */
  async listMessages(sessionId: string): Promise<DevinMessage[]> {
    const all: DevinMessage[] = [];
    let after: string | undefined;
    for (let i = 0; i < 50; i++) {
      const page = await requestJson<Paginated<DevinMessage>>(
        this.fetchImpl,
        `${this.base}/sessions/${encodeURIComponent(sessionId)}/messages`,
        { headers: this.headers(), query: { first: 200, after } },
      );
      all.push(...(page?.items ?? []));
      if (!page?.has_next_page || !page.end_cursor) break;
      after = page.end_cursor;
    }
    all.sort((a, b) => a.created_at - b.created_at);
    return all;
  }

  /** Send a message. The API resumes the session automatically if it is suspended. */
  async sendMessage(sessionId: string, message: string): Promise<void> {
    await requestJson(this.fetchImpl, `${this.base}/sessions/${encodeURIComponent(sessionId)}/messages`, {
      method: "POST",
      headers: this.headers(),
      body: { message },
    });
  }

  async createSession(input: CreateSessionInput): Promise<DevinSession> {
    const session = await requestJson<DevinSession>(this.fetchImpl, `${this.base}/sessions`, {
      method: "POST",
      headers: this.headers(),
      body: {
        prompt: input.prompt,
        title: input.title,
        tags: input.tags,
        repos: input.repos,
        playbook_id: input.playbookId,
        max_acu_limit: input.maxAcuLimit,
      },
    });
    if (!session) throw new Error("Devin returned an empty response when creating a session");
    return session;
  }
}

/** Devin timestamps are unix seconds; normalize to milliseconds (tolerating ms input). */
export function toEpochMs(ts: number): number {
  return ts > 1e12 ? ts : ts * 1000;
}
