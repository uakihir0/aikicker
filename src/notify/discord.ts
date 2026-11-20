import { type FetchLike, requestJson } from "../http.ts";
import type { EscalationNotice, HumanReply, Notifier, OpenedEscalation } from "./notifier.ts";

interface DiscordMessage {
  id: string;
  content: string;
  author: { id: string; username: string; global_name?: string | null; bot?: boolean };
}

const API = "https://discord.com/api/v10";
const MAX_CONTENT = 2000;

/**
 * Discord notifier backed by a bot token (REST only, no gateway connection),
 * so it works from short-lived cron runs such as GitHub Actions.
 *
 * - Each escalation is posted to `channelId` and a thread is opened on it.
 * - On later runs the thread is polled; human replies are forwarded to Devin.
 *
 * The bot needs: View Channel, Send Messages, Create Public Threads,
 * Send Messages in Threads, Read Message History, and the privileged
 * "Message Content" intent enabled in the Developer Portal (otherwise
 * reply contents arrive empty).
 */
export class DiscordNotifier implements Notifier {
  readonly canReceiveReplies = true;
  private readonly token: string;
  private readonly channelId: string;
  private readonly allowedUserIds: Set<string>;
  private readonly mention: string | undefined;
  private readonly fetchImpl: FetchLike;

  constructor(opts: {
    token: string;
    channelId: string;
    allowedUserIds?: string[];
    mention?: string;
    fetch?: FetchLike;
  }) {
    this.token = opts.token;
    this.channelId = opts.channelId;
    this.allowedUserIds = new Set(opts.allowedUserIds ?? []);
    this.mention = opts.mention;
    this.fetchImpl = opts.fetch ?? fetch;
  }

  private headers() {
    return { authorization: `Bot ${this.token}`, "user-agent": "DiscordBot (aikicker, 0.1.0)" };
  }

  async openEscalation(n: EscalationNotice): Promise<OpenedEscalation> {
    const header = `🚨 **aikicker: human input needed** — \`${n.target}\` (${n.repos.join(", ")})`;
    const lines = [
      this.mention ? `${this.mention} ${header}` : header,
      ...(n.sessionUrl ? [`Session: <${n.sessionUrl}>`] : []),
      `**Reason:** ${n.reason}`,
      `**Question:** ${n.question}`,
      "",
      "Reply in this thread to answer Devin (your reply is forwarded as-is).",
      "Commands: `!pause` stop watching · `!resume` start again · `!done` mark goal as achieved",
    ];
    const opener = await this.postMessage(this.channelId, lines.join("\n"), Boolean(this.mention));

    const thread = await requestJson<{ id: string }>(
      this.fetchImpl,
      `${API}/channels/${this.channelId}/messages/${opener.id}/threads`,
      {
        method: "POST",
        headers: this.headers(),
        body: { name: truncate(`aikicker: ${n.target}`, 100), auto_archive_duration: 10080 },
      },
    );
    if (!thread) throw new Error("Discord returned an empty response when creating a thread");
    return { threadId: thread.id, lastSeenId: undefined };
  }

  async fetchReplies(threadId: string, afterId: string | undefined): Promise<HumanReply[]> {
    const messages: DiscordMessage[] = [];
    // A thread's first message ID equals the thread ID, so "after thread ID" covers everything.
    let cursor = afterId ?? threadId;
    for (let i = 0; i < 10; i++) {
      const batch =
        (await requestJson<DiscordMessage[]>(this.fetchImpl, `${API}/channels/${threadId}/messages`, {
          headers: this.headers(),
          query: { after: cursor, limit: 100 },
          allow404: true,
        })) ?? [];
      if (batch.length === 0) break;
      messages.push(...batch);
      cursor = batch.reduce((max, m) => (compareSnowflake(m.id, max) > 0 ? m.id : max), cursor);
      if (batch.length < 100) break;
    }
    messages.sort((a, b) => compareSnowflake(a.id, b.id));
    return messages
      .filter((m) => !m.author.bot)
      .filter((m) => this.allowedUserIds.size === 0 || this.allowedUserIds.has(m.author.id))
      .map((m) => ({
        id: m.id,
        authorId: m.author.id,
        authorName: m.author.global_name ?? m.author.username,
        content: m.content,
      }));
  }

  async postToThread(threadId: string, text: string): Promise<void> {
    await this.postMessage(threadId, text, false);
  }

  async announce(text: string): Promise<void> {
    await this.postMessage(this.channelId, text, false);
  }

  private async postMessage(channelId: string, content: string, allowMentions: boolean): Promise<DiscordMessage> {
    const msg = await requestJson<DiscordMessage>(this.fetchImpl, `${API}/channels/${channelId}/messages`, {
      method: "POST",
      headers: this.headers(),
      body: {
        content: truncate(content, MAX_CONTENT),
        // Never let forwarded agent text ping @everyone etc.; only the configured mention.
        allowed_mentions: allowMentions ? { parse: ["users", "roles"] } : { parse: [] },
      },
    });
    if (!msg) throw new Error("Discord returned an empty response when posting a message");
    return msg;
  }
}

export function compareSnowflake(a: string, b: string): number {
  const x = BigInt(a);
  const y = BigInt(b);
  return x < y ? -1 : x > y ? 1 : 0;
}

function truncate(s: string, max: number): string {
  return s.length <= max ? s : `${s.slice(0, max - 1)}…`;
}
