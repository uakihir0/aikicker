export type FetchLike = typeof fetch;

export class HttpError extends Error {
  override name = "HttpError";
  readonly status: number;
  readonly body: string;
  constructor(method: string, url: string, status: number, body: string) {
    super(`${method} ${redact(url)} failed with HTTP ${status}: ${body.slice(0, 500)}`);
    this.status = status;
    this.body = body;
  }
}

export interface RequestOptions {
  method?: string;
  headers?: Record<string, string>;
  body?: unknown;
  /** Query parameters; array values are sent as repeated keys. */
  query?: Record<string, string | number | boolean | string[] | undefined>;
  timeoutMs?: number;
  /** Return null instead of throwing on 404. */
  allow404?: boolean;
}

const RETRYABLE = new Set([408, 429, 500, 502, 503, 504]);
const MAX_ATTEMPTS = 3;

/**
 * Small JSON HTTP client with timeouts and retry on 429/5xx (honoring
 * Retry-After and Discord's `retry_after`).
 */
export async function requestJson<T>(
  fetchImpl: FetchLike,
  url: string,
  opts: RequestOptions = {},
): Promise<T | null> {
  const method = opts.method ?? "GET";
  const fullUrl = withQuery(url, opts.query);
  const headers: Record<string, string> = { accept: "application/json", ...opts.headers };
  let body: string | undefined;
  if (opts.body !== undefined) {
    headers["content-type"] = "application/json";
    body = JSON.stringify(opts.body);
  }

  for (let attempt = 1; ; attempt++) {
    let res: Response;
    try {
      res = await fetchImpl(fullUrl, {
        method,
        headers,
        body,
        signal: AbortSignal.timeout(opts.timeoutMs ?? 30_000),
      });
    } catch (err) {
      if (attempt < MAX_ATTEMPTS) {
        await sleep(backoffMs(attempt));
        continue;
      }
      throw new Error(`${method} ${redact(fullUrl)} failed: ${(err as Error).message}`, { cause: err });
    }

    if (res.status === 404 && opts.allow404) return null;
    if (res.status === 204) return null;

    const text = await res.text();
    if (res.ok) return text ? (JSON.parse(text) as T) : null;

    if (RETRYABLE.has(res.status) && attempt < MAX_ATTEMPTS) {
      await sleep(retryAfterMs(res, text) ?? backoffMs(attempt));
      continue;
    }
    throw new HttpError(method, fullUrl, res.status, text);
  }
}

function withQuery(url: string, query: RequestOptions["query"]): string {
  if (!query) return url;
  const u = new URL(url);
  for (const [k, v] of Object.entries(query)) {
    if (v === undefined) continue;
    if (Array.isArray(v)) for (const item of v) u.searchParams.append(k, item);
    else u.searchParams.set(k, String(v));
  }
  return u.toString();
}

function retryAfterMs(res: Response, body: string): number | undefined {
  const header = res.headers.get("retry-after");
  if (header && !Number.isNaN(Number(header))) return Math.min(Number(header) * 1000, 60_000);
  try {
    const parsed = JSON.parse(body) as { retry_after?: number };
    if (typeof parsed.retry_after === "number") return Math.min(parsed.retry_after * 1000, 60_000);
  } catch {
    // not JSON
  }
  return undefined;
}

function backoffMs(attempt: number): number {
  return 500 * 2 ** (attempt - 1);
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

function redact(url: string): string {
  return url.replace(/(token|key)=[^&]+/gi, "$1=***");
}
