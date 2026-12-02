import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import { z } from "zod";

/**
 * Persistent state between runs. In GitHub Actions this file is carried
 * across scheduled runs with actions/cache (see examples/).
 */
const EscalationSchema = z.object({
  /** Why we escalated (shown to humans and used for de-duplication). */
  reason: z.string(),
  /** Session the escalation is about. */
  sessionId: z.string().nullable(),
  openedAt: z.string(),
  /** Discord thread opened for this escalation, when Discord is configured. */
  discordThreadId: z.string().optional(),
  /** Newest Discord message already processed in the thread. */
  discordLastSeenId: z.string().optional(),
  /** Session status snapshot when escalated; a change closes the escalation. */
  sessionStatusKey: z.string().optional(),
});
export type Escalation = z.infer<typeof EscalationSchema>;

const TargetStateSchema = z.object({
  sessionId: z.string().nullable().default(null),
  /** Kicks sent to `sessionId`. Reset when the session changes. */
  kicks: z.number().int().nonnegative().default(0),
  lastKickAt: z.string().optional(),
  /** Fingerprint of the session's PRs when we last kicked; a change counts as progress. */
  prSignatureAtKick: z.string().optional(),
  /** Sessions created by aikicker for this target. */
  sessionsCreated: z.number().int().nonnegative().default(0),
  escalation: EscalationSchema.optional(),
  /** Paused by a human (e.g. `!pause` on Discord): no kicks or escalations. */
  paused: z.boolean().default(false),
  /** Marked done by a human (`!done`) or because the goal was met. */
  doneAt: z.string().optional(),
  /** Who decided `doneAt`: the goal checks (re-armed by new session activity) or a human (`!done`, sticky). */
  doneBy: z.enum(["goal", "human"]).optional(),
  /** Fingerprint of the target definition `doneAt` refers to; a changed goal re-arms the target. */
  goalHash: z.string().optional(),
  /** LLM verdicts by input hash, reused while the input is unchanged. */
  verdicts: z.record(z.string(), z.object({ met: z.boolean(), reason: z.string() })).default({}),
  lastCheckedAt: z.string().optional(),
  lastSummary: z.string().optional(),
});
export type TargetState = z.infer<typeof TargetStateSchema>;

const StateSchema = z.object({
  version: z.literal(1),
  targets: z.record(z.string(), TargetStateSchema).default({}),
});
export type State = z.infer<typeof StateSchema>;

export function emptyTargetState(): TargetState {
  return TargetStateSchema.parse({});
}

export function emptyState(): State {
  return { version: 1, targets: {} };
}

export async function loadState(path: string): Promise<State> {
  let text: string;
  try {
    text = await readFile(path, "utf8");
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return emptyState();
    throw err;
  }
  const parsed = StateSchema.safeParse(JSON.parse(text));
  if (!parsed.success) {
    throw new Error(`State file ${path} is corrupted:\n${z.prettifyError(parsed.error)}`);
  }
  return parsed.data;
}

/** Atomically write the state file (write to temp file, then rename). */
export async function saveState(path: string, state: State): Promise<void> {
  await mkdir(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  await writeFile(tmp, `${JSON.stringify(state, null, 2)}\n`, "utf8");
  await rename(tmp, path);
}
