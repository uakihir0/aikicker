import { z } from "zod";
import { type FetchLike, requestJson } from "../http.ts";
import {
  type GoalJudgeInput,
  type GoalVerdict,
  GoalVerdictSchema,
  JUDGE_SYSTEM,
  judgePrompt,
  type LlmApi,
  SESSION_SYSTEM,
  type SessionJudgeInput,
  sessionPrompt,
  type Triage,
  TRIAGE_SYSTEM,
  type TriageInput,
  TriageSchema,
  triagePrompt,
} from "./llm.ts";

export const OPENCODE_GO_BASE_URL = "https://opencode.ai/inference/go/openai/v1";
export const USER_AGENT = "aikicker/0.1.0";

interface ChatMessage {
  role: "system" | "user" | "assistant";
  content: string;
}

interface ChatCompletion {
  choices?: { message?: { content?: string | null }; finish_reason?: string | null }[];
}

export interface OpenCodeGoOptions {
  apiKey: string | undefined;
  model: string;
  baseUrl?: string;
  /** Sent as `reasoning_effort` when set. Accepted values depend on the model. */
  effort?: string;
  /** Use `response_format: json_schema` (for models with structured output support). */
  jsonSchema?: boolean;
  fetch?: FetchLike;
}

/**
 * LLM backed by OpenCode Go through its OpenAI-compatible Chat Completions
 * endpoint. OpenCode Go requires a client-specific User-Agent and a stable
 * `x-opencode-session` per conversation.
 */
export class OpenCodeGoLlm implements LlmApi {
  private readonly opts: OpenCodeGoOptions;
  private readonly fetchImpl: FetchLike;

  constructor(opts: OpenCodeGoOptions) {
    this.opts = opts;
    this.fetchImpl = opts.fetch ?? fetch;
  }

  judgeGoal(input: GoalJudgeInput): Promise<GoalVerdict> {
    return this.ask("goal_verdict", JUDGE_SYSTEM, judgePrompt(input), GoalVerdictSchema, input.conversationId);
  }

  judgeSession(input: SessionJudgeInput): Promise<GoalVerdict> {
    return this.ask("session_verdict", SESSION_SYSTEM, sessionPrompt(input), GoalVerdictSchema, input.conversationId);
  }

  triageWaiting(input: TriageInput): Promise<Triage> {
    return this.ask("triage", TRIAGE_SYSTEM, triagePrompt(input), TriageSchema, input.conversationId);
  }

  private async ask<S extends z.ZodObject>(
    name: string,
    system: string,
    prompt: string,
    schema: S,
    conversationId: string,
  ): Promise<z.infer<S>> {
    if (!this.opts.apiKey) throw new Error("OPENCODE_API_KEY is required for llm checks and triage");
    // `$schema` is dropped: some OpenAI-compatible backends reject unknown keywords in strict mode.
    const { $schema: _ignored, ...jsonSchema } = z.toJSONSchema(schema);
    const messages: ChatMessage[] = [
      {
        role: "system",
        content: `${system}\n\nReply with a single JSON object that matches this JSON Schema, and nothing else:\n${JSON.stringify(jsonSchema)}`,
      },
      { role: "user", content: prompt },
    ];

    // One retry with feedback when the reply is not valid JSON for the schema.
    for (let attempt = 1; ; attempt++) {
      const content = await this.complete(name, messages, jsonSchema, conversationId);
      const parsed = parseJsonReply(content, schema);
      if (parsed.ok) return parsed.value;
      if (attempt >= 2) throw new Error(`LLM reply did not match the expected schema: ${parsed.error}`);
      messages.push(
        { role: "assistant", content },
        {
          role: "user",
          content: `That reply was not valid: ${parsed.error}\nReply again with only the JSON object matching the schema.`,
        },
      );
    }
  }

  private async complete(
    name: string,
    messages: ChatMessage[],
    jsonSchema: unknown,
    conversationId: string,
  ): Promise<string> {
    const base = (this.opts.baseUrl ?? OPENCODE_GO_BASE_URL).replace(/\/$/, "");
    const res = await requestJson<ChatCompletion>(this.fetchImpl, `${base}/chat/completions`, {
      method: "POST",
      timeoutMs: 300_000,
      headers: {
        authorization: `Bearer ${this.opts.apiKey}`,
        "user-agent": USER_AGENT,
        "x-opencode-session": conversationId,
      },
      body: {
        model: this.opts.model,
        messages,
        max_tokens: 16000,
        ...(this.opts.effort ? { reasoning_effort: this.opts.effort } : {}),
        ...(this.opts.jsonSchema === false
          ? {}
          : { response_format: { type: "json_schema", json_schema: { name, strict: true, schema: jsonSchema } } }),
      },
    });
    const choice = res?.choices?.[0];
    const content = choice?.message?.content;
    if (choice?.finish_reason === "length") throw new Error("LLM reply was cut off (max_tokens reached)");
    if (!content) {
      throw new Error(`LLM returned no content (finish_reason: ${choice?.finish_reason ?? "unknown"})`);
    }
    return content;
  }
}

/** Parse a JSON object from a model reply, tolerating code fences or surrounding prose. */
export function parseJsonReply<S extends z.ZodType>(
  content: string,
  schema: S,
): { ok: true; value: z.infer<S> } | { ok: false; error: string } {
  const candidates = [content.trim()];
  const fenced = /```(?:json)?\s*([\s\S]*?)```/.exec(content);
  if (fenced?.[1]) candidates.push(fenced[1].trim());
  const start = content.indexOf("{");
  const end = content.lastIndexOf("}");
  if (start !== -1 && end > start) candidates.push(content.slice(start, end + 1));

  let lastError = "no JSON object found";
  for (const c of candidates) {
    let json: unknown;
    try {
      json = JSON.parse(c);
    } catch {
      continue;
    }
    const result = schema.safeParse(json);
    if (result.success) return { ok: true, value: result.data };
    lastError = z.prettifyError(result.error);
  }
  return { ok: false, error: lastError };
}
