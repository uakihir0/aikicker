import assert from "node:assert/strict";
import { test } from "node:test";
import { DevinClient } from "../src/devin/client.ts";

function client(responses: Record<string, unknown>) {
  const calls: { method: string; url: string; body?: unknown; auth: string | null }[] = [];
  const impl = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    calls.push({
      method: init?.method ?? "GET",
      url,
      body: init?.body ? JSON.parse(String(init.body)) : undefined,
      auth: new Headers(init?.headers).get("authorization"),
    });
    const key = Object.keys(responses).find((k) => url.includes(k));
    if (!key) return new Response("not found", { status: 404 });
    return new Response(JSON.stringify(responses[key]), { status: 200 });
  }) as typeof fetch;
  return { calls, c: new DevinClient({ baseUrl: "https://api.devin.ai", orgId: "org-1", apiKey: "cog_x", fetch: impl }) };
}

const s = (id: string, created: number, tags: string[] = ["t"]) => ({
  session_id: id, url: "u", status: "running", tags, created_at: created, updated_at: created, acus_consumed: 0, pull_requests: [],
});

test("findLatestSession filters by tags and picks the newest", async () => {
  const { c, calls } = client({ "/sessions?": { items: [s("old", 1), s("new", 3), s("other", 5, ["x"])] } });
  const found = await c.findLatestSession(["t"]);
  assert.equal(found?.session_id, "new");
  assert.equal(calls[0]!.auth, "Bearer cog_x");
  const u = new URL(calls[0]!.url);
  assert.equal(u.pathname, "/v3/organizations/org-1/sessions");
  assert.deepEqual(u.searchParams.getAll("tags"), ["t"]);
});

test("getSession returns null on 404", async () => {
  const { c } = client({});
  assert.equal(await c.getSession("devin-missing"), null);
});

test("listMessages follows pagination", async () => {
  const pages: Record<string, unknown> = {
    "after=c1": { items: [{ event_id: "2", source: "user", message: "b", created_at: 2 }], has_next_page: false },
    "/messages?first=200": { items: [{ event_id: "1", source: "devin", message: "a", created_at: 1 }], has_next_page: true, end_cursor: "c1" },
  };
  const { c } = client(pages);
  const msgs = await c.listMessages("devin-1");
  assert.deepEqual(msgs.map((m) => m.event_id), ["1", "2"]);
});

test("sendMessage posts to the session messages endpoint", async () => {
  const { c, calls } = client({ "/messages": s("devin-1", 1) });
  await c.sendMessage("devin-1", "hello");
  assert.equal(calls[0]!.method, "POST");
  assert.equal(new URL(calls[0]!.url).pathname, "/v3/organizations/org-1/sessions/devin-1/messages");
  assert.deepEqual(calls[0]!.body, { message: "hello" });
});
