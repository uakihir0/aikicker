import assert from "node:assert/strict";
import { test } from "node:test";
import { TriageSchema } from "../src/llm/llm.ts";
import { OpenCodeGoLlm, parseJsonReply } from "../src/llm/opencode.ts";

function fakeFetch(replies: string[]) {
  const calls: { url: string; headers: Headers; body: Record<string, unknown> }[] = [];
  const impl = (async (input: string | URL | Request, init?: RequestInit) => {
    calls.push({ url: String(input), headers: new Headers(init?.headers), body: JSON.parse(String(init?.body)) });
    const content = replies[Math.min(calls.length - 1, replies.length - 1)];
    return new Response(JSON.stringify({ choices: [{ message: { content }, finish_reason: "stop" }] }), { status: 200 });
  }) as typeof fetch;
  return { calls, impl };
}

const judgeInput = { goal: "g", criterion: "c", evidence: "e", conversationId: "aikicker-t1-devin-1-judge" };

test("calls OpenCode Go chat completions with the required headers and JSON schema", async () => {
  const { calls, impl } = fakeFetch(['{"met":true,"reason":"ok"}']);
  const llm = new OpenCodeGoLlm({ apiKey: "k", model: "deepseek-v4.1-flash", effort: "high", fetch: impl });
  const verdict = await llm.judgeGoal(judgeInput);
  assert.deepEqual(verdict, { met: true, reason: "ok" });

  const c = calls[0]!;
  assert.equal(c.url, "https://opencode.ai/inference/go/openai/v1/chat/completions");
  assert.equal(c.headers.get("authorization"), "Bearer k");
  assert.equal(c.headers.get("user-agent"), "aikicker/0.1.0");
  assert.equal(c.headers.get("x-opencode-session"), "aikicker-t1-devin-1-judge");
  assert.equal(c.body.model, "deepseek-v4.1-flash");
  assert.equal(c.body.reasoning_effort, "high");
  const rf = c.body.response_format as { type: string; json_schema: { name: string; schema: { required: string[] } } };
  assert.equal(rf.type, "json_schema");
  assert.deepEqual(rf.json_schema.schema.required.sort(), ["met", "reason"]);
});

test("omits response_format when jsonSchema is false and effort when unset", async () => {
  const { calls, impl } = fakeFetch(['{"met":false,"reason":"no"}']);
  const llm = new OpenCodeGoLlm({ apiKey: "k", model: "minimax-m3", jsonSchema: false, fetch: impl });
  await llm.judgeGoal(judgeInput);
  assert.equal(calls[0]!.body.response_format, undefined);
  assert.equal(calls[0]!.body.reasoning_effort, undefined);
});

test("retries once with feedback when the reply does not match the schema", async () => {
  const { calls, impl } = fakeFetch(["I think it is met.", '```json\n{"met":true,"reason":"fixed"}\n```']);
  const llm = new OpenCodeGoLlm({ apiKey: "k", model: "deepseek-v4.1-flash", fetch: impl });
  assert.deepEqual(await llm.judgeGoal(judgeInput), { met: true, reason: "fixed" });
  assert.equal(calls.length, 2);
  const msgs = calls[1]!.body.messages as { role: string; content: string }[];
  assert.equal(msgs.at(-2)!.role, "assistant");
  assert.match(msgs.at(-1)!.content, /not valid/);
});

test("gives up after the retry", async () => {
  const { impl } = fakeFetch(["nope"]);
  const llm = new OpenCodeGoLlm({ apiKey: "k", model: "deepseek-v4.1-flash", fetch: impl });
  await assert.rejects(llm.judgeGoal(judgeInput), /did not match the expected schema/);
});

test("requires an API key only when actually called", async () => {
  const llm = new OpenCodeGoLlm({ apiKey: undefined, model: "deepseek-v4.1-flash" });
  await assert.rejects(llm.judgeGoal(judgeInput), /OPENCODE_API_KEY is required/);
});

test("parseJsonReply accepts surrounding prose", () => {
  const r = parseJsonReply(
    'Sure: {"needs_human":false,"reason":"r","question_for_human":"","message_to_agent":"go"} done',
    TriageSchema,
  );
  assert.equal(r.ok, true);
});
