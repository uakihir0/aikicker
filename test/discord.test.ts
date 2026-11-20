import assert from "node:assert/strict";
import { test } from "node:test";
import { DiscordNotifier } from "../src/notify/discord.ts";

interface Call {
  method: string;
  url: string;
  body: unknown;
  auth: string | null;
}

function fakeFetch(responder: (c: Call) => unknown) {
  const calls: Call[] = [];
  const impl = (async (input: string | URL | Request, init?: RequestInit) => {
    const headers = new Headers(init?.headers);
    const call: Call = {
      method: init?.method ?? "GET",
      url: String(input),
      body: init?.body ? JSON.parse(String(init.body)) : undefined,
      auth: headers.get("authorization"),
    };
    calls.push(call);
    return new Response(JSON.stringify(responder(call)), { status: 200, headers: { "content-type": "application/json" } });
  }) as typeof fetch;
  return { calls, impl };
}

test("openEscalation posts to the channel and opens a thread on that message", async () => {
  const { calls, impl } = fakeFetch((c) =>
    c.url.endsWith("/threads") ? { id: "900" } : { id: "800", content: "", author: { id: "bot", username: "bot", bot: true } },
  );
  const d = new DiscordNotifier({ token: "tok", channelId: "C1", mention: "<@&R1>", fetch: impl });
  const opened = await d.openEscalation({
    target: "t1",
    repos: ["acme/app"],
    sessionUrl: "https://app.devin.ai/sessions/1",
    reason: "needs a key",
    question: "Which account?",
  });
  assert.equal(opened.threadId, "900");
  assert.equal(calls[0]!.url, "https://discord.com/api/v10/channels/C1/messages");
  assert.equal(calls[0]!.auth, "Bot tok");
  const body = calls[0]!.body as { content: string; allowed_mentions: unknown };
  assert.match(body.content, /^<@&R1> /);
  assert.match(body.content, /Which account\?/);
  assert.deepEqual(body.allowed_mentions, { parse: ["users", "roles"] });
  assert.equal(calls[1]!.url, "https://discord.com/api/v10/channels/C1/messages/800/threads");
});

test("fetchReplies drops bots and non-allowed users and sorts oldest first", async () => {
  const { calls, impl } = fakeFetch(() => [
    { id: "1003", content: "second", author: { id: "u1", username: "alice" } },
    { id: "1002", content: "from bot", author: { id: "b", username: "aikicker", bot: true } },
    { id: "1001", content: "first", author: { id: "u1", username: "alice", global_name: "Alice" } },
    { id: "1004", content: "stranger", author: { id: "u9", username: "eve" } },
  ]);
  const d = new DiscordNotifier({ token: "tok", channelId: "C1", allowedUserIds: ["u1"], fetch: impl });
  const replies = await d.fetchReplies("900", "1000");
  assert.deepEqual(
    replies.map((r) => [r.id, r.authorName, r.content]),
    [
      ["1001", "Alice", "first"],
      ["1003", "alice", "second"],
    ],
  );
  assert.match(calls[0]!.url, /channels\/900\/messages\?after=1000&limit=100/);
});

test("posted agent text never pings everyone", async () => {
  const { calls, impl } = fakeFetch(() => ({ id: "1", content: "", author: { id: "b", username: "b", bot: true } }));
  const d = new DiscordNotifier({ token: "tok", channelId: "C1", fetch: impl });
  await d.postToThread("900", "@everyone look");
  assert.deepEqual((calls[0]!.body as { allowed_mentions: unknown }).allowed_mentions, { parse: [] });
});
