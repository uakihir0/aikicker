import { readFile } from "node:fs/promises";
import { parse as parseYaml } from "yaml";
import { z } from "zod";

/**
 * Declarative goal checks. A goal is met only when every check passes.
 * Deterministic checks run first; `llm` checks run only when all
 * deterministic checks already pass (to save tokens).
 */
const RepoName = z.string().regex(/^[^/\s]+\/[^/\s]+$/, "must be in owner/repo form");

/**
 * Repository a check applies to. Must be one of the target's repos.
 * - pr / ci: omitted = every target repo in which the session opened a PR.
 * - file: may be omitted only when the target has a single repo.
 */
const CheckRepo = RepoName.optional();

const PrCheck = z.object({
  type: z.literal("pr"),
  repo: CheckRepo,
  /** Required PR state. `merged` implies the PR was closed via merge. */
  state: z.enum(["open", "merged"]).default("merged"),
  /** Explicit PR number. Defaults to the PR(s) Devin reported on the session. */
  number: z.number().int().positive().optional(),
});

const CiCheck = z.object({
  type: z.literal("ci"),
  repo: CheckRepo,
  /** Explicit PR number. Defaults to the PR(s) Devin reported on the session. */
  number: z.number().int().positive().optional(),
  /** Check-run names that must be present and green. Empty = all reported checks. */
  required: z.array(z.string()).default([]),
});

const FileCheck = z
  .object({
    type: z.literal("file"),
    repo: CheckRepo,
    path: z.string().min(1),
    /** Git ref to inspect. Defaults to the repository's default branch. */
    ref: z.string().optional(),
    contains: z.string().optional(),
    /** JavaScript regular expression source, matched against the file content. */
    matches: z.string().optional(),
    /** Set to false to require the file to be absent. */
    exists: z.boolean().default(true),
  })
  .refine((c) => c.matches === undefined || isValidRegex(c.matches), {
    message: "`matches` must be a valid regular expression",
    path: ["matches"],
  });

const CommandCheck = z.object({
  type: z.literal("command"),
  /** Shell command; passes when it exits with status 0. */
  run: z.string().min(1),
  cwd: z.string().optional(),
  timeoutSeconds: z.number().int().positive().default(300),
});

const LlmCheck = z.object({
  type: z.literal("llm"),
  /** Natural-language acceptance criterion. Defaults to the goal description. */
  criterion: z.string().optional(),
});

/**
 * The LLM reads the session conversation and decides whether the agent has
 * finished the task with nothing left to do. Default when no checks are given.
 */
const SessionCheck = z.object({
  type: z.literal("session"),
  /** Extra completion criterion on top of the session's own instructions. */
  criterion: z.string().optional(),
  /** Number of most recent messages given to the LLM (the first instruction is always included). */
  recentMessages: z.number().int().positive().default(30),
});

export const CheckSchema = z.discriminatedUnion("type", [
  PrCheck,
  CiCheck,
  FileCheck,
  CommandCheck,
  LlmCheck,
  SessionCheck,
]);
export type Check = z.infer<typeof CheckSchema>;

export const DEFAULT_LLM_MODEL = "deepseek-v4.1-flash";
export const DEFAULT_LLM_BASE_URL = "https://opencode.ai/inference/go/openai/v1";

const POLICY_DEFAULTS = {
  maxKicks: 5,
  kickCooldownMinutes: 30,
  stallMinutes: 60,
  onSessionEnded: "escalate",
  maxSessions: 3,
  keepAlive: false,
} as const;

/** Policy fields without defaults, so that partial overrides can be layered. */
const PolicyOverrideSchema = z.object({
  /** Maximum number of kicks sent to a single session before escalating. */
  maxKicks: z.number().int().nonnegative().optional(),
  /** Minimum minutes between two kicks to the same session. */
  kickCooldownMinutes: z.number().nonnegative().optional(),
  /** A "working" session with no activity for this long is considered stalled. */
  stallMinutes: z.number().positive().optional(),
  /** What to do when the session has exited/errored (or none exists) but the goal is not met. */
  onSessionEnded: z.enum(["escalate", "create"]).optional(),
  /** Upper bound on sessions aikicker creates for one target (with onSessionEnded: create). */
  maxSessions: z.number().int().nonnegative().optional(),
  /**
   * Never let the session rest: wake it even after the goal is met or when a
   * user put it to sleep, keep kicking past maxKicks, and when a human seems
   * needed tell Devin to proceed on its best assumption (humans are only notified).
   */
  keepAlive: z.boolean().optional(),
});
type PolicyOverride = z.infer<typeof PolicyOverrideSchema>;
export type Policy = { [K in keyof PolicyOverride]-?: Exclude<PolicyOverride[K], undefined> };

const DevinTargetSchema = z.object({
  /** Pin a specific session. If omitted, the newest session matching `tags` is used. */
  sessionId: z.string().optional(),
  /** Tags used to discover the session. Defaults to [`aikicker:<target name>`]. */
  tags: z.array(z.string()).optional(),
  /** Prompt used when aikicker has to create a session. Defaults to one built from the goal. */
  prompt: z.string().optional(),
  playbookId: z.string().optional(),
  maxAcuLimit: z.number().int().positive().optional(),
});

export const TargetSchema = z.object({
  name: z
    .string()
    .regex(/^[A-Za-z0-9._-]+$/, "use only letters, digits, '.', '_' and '-'"),
  /** GitHub repository in `owner/repo` form (shorthand for a single-entry `repos`). */
  repo: RepoName.optional(),
  /**
   * Repositories the Devin session works on. A session may span several
   * repositories; PRs are tracked per repository.
   */
  repos: z.array(RepoName).min(1).optional(),
  goal: z
    .object({
      /** What "done" means. Optional: the session's own instructions define the task by default. */
      description: z.string().min(1).optional(),
      /** Defaults to a single `session` check. */
      checks: z.array(CheckSchema).default([]),
    })
    .default({ checks: [] }),
  devin: DevinTargetSchema.default({}),
  policy: PolicyOverrideSchema.default({}),
  /** Set to false to skip this target without removing it. */
  enabled: z.boolean().default(true),
});
export type TargetInput = z.infer<typeof TargetSchema>;

/**
 * Rule that turns every matching Devin session into a target at run time
 * (re-evaluated on each tick, so new sessions are picked up automatically).
 * A session matches when it satisfies every condition given.
 */
export const DiscoverSchema = z
  .object({
    /** The session title must start with this (case-sensitive), e.g. "[yolo]". */
    titlePrefix: z.string().min(1).optional(),
    /**
     * The session must work on at least one of these repositories. Devin's API
     * does not return a session's repositories, so they are taken from the
     * pull requests the session opened.
     */
    repos: z.array(RepoName).min(1).optional(),
    /** Policy for the discovered targets, layered over `defaults.policy`. */
    policy: PolicyOverrideSchema.default({}),
  })
  .refine((r) => r.titlePrefix !== undefined || r.repos !== undefined, {
    message: "set `titlePrefix` and/or `repos`",
  })
  .refine((r) => r.policy.onSessionEnded !== "create", {
    message: "onSessionEnded: create is not supported for discovered sessions",
    path: ["policy", "onSessionEnded"],
  });
export type DiscoverRuleInput = z.infer<typeof DiscoverSchema>;

const DiscordSchema = z.object({
  /** Channel where escalations are posted (a thread is opened per escalation). */
  channelId: z.string().min(1),
  /**
   * Discord user IDs allowed to instruct Devin through thread replies.
   * Replies from anyone else are ignored. Empty = anyone who can post in the thread.
   */
  allowedUserIds: z.array(z.string()).default([]),
  /** Optional mention prefix for escalation posts, e.g. "<@&ROLE_ID>". */
  mention: z.string().optional(),
});

export const ConfigSchema = z.object({
  version: z.literal(1),
  devin: z
    .object({
      /** Devin organization ID (`org-...`). Falls back to $DEVIN_ORG_ID. */
      orgId: z.string().optional(),
      baseUrl: z.url().default("https://api.devin.ai"),
    })
    .default({ baseUrl: "https://api.devin.ai" }),
  /** LLM used for `llm` checks and waiting-for-user triage (OpenCode Go). */
  llm: z
    .object({
      provider: z.literal("opencode-go").default("opencode-go"),
      /** OpenCode Go model ID (see https://opencode.ai/inference/go/v1/models). */
      model: z.string().min(1).default(DEFAULT_LLM_MODEL),
      /** OpenAI-compatible endpoint of OpenCode Go. */
      baseUrl: z.url().default(DEFAULT_LLM_BASE_URL),
      /** Sent as `reasoning_effort`; accepted values depend on the model. Omitted = model default. */
      effort: z.string().optional(),
      /** Request JSON-schema structured output. Turn off for models without structured output support. */
      jsonSchema: z.boolean().default(true),
    })
    .default({ provider: "opencode-go", model: DEFAULT_LLM_MODEL, baseUrl: DEFAULT_LLM_BASE_URL, jsonSchema: true }),
  notify: z
    .object({
      discord: DiscordSchema.optional(),
    })
    .default({}),
  defaults: z.object({ policy: PolicyOverrideSchema.default({}) }).default({ policy: {} }),
  targets: z.array(TargetSchema).default([]),
  /** Watch Devin sessions found by these rules, in addition to `targets`. */
  discover: z.array(DiscoverSchema).default([]),
});
export type ConfigInput = z.infer<typeof ConfigSchema>;

export type Target = Omit<TargetInput, "policy" | "devin" | "repo" | "repos"> & {
  /**
   * Normalized, de-duplicated list of repositories. Never empty for configured
   * targets; for discovered ones, the repos of the session's PRs (maybe none yet).
   */
  repos: string[];
  policy: Policy;
  devin: TargetInput["devin"] & { tags: string[] };
};

export type DiscoverRule = Omit<DiscoverRuleInput, "policy"> & { policy: Policy };

export type Config = Omit<ConfigInput, "targets" | "defaults" | "discover"> & {
  devin: ConfigInput["devin"] & { orgId: string };
  targets: Target[];
  discover: DiscoverRule[];
};

export class ConfigError extends Error {
  override name = "ConfigError";
}

function isValidRegex(source: string): boolean {
  try {
    new RegExp(source);
    return true;
  } catch {
    return false;
  }
}

/** Parse and normalize a config object (already decoded from YAML/JSON). */
export function parseConfig(raw: unknown, env: NodeJS.ProcessEnv = process.env): Config {
  const result = ConfigSchema.safeParse(raw);
  if (!result.success) {
    throw new ConfigError(`Invalid config:\n${z.prettifyError(result.error)}`);
  }
  const cfg = result.data;

  const orgId = cfg.devin.orgId ?? env.DEVIN_ORG_ID;
  if (!orgId) {
    throw new ConfigError("Devin organization ID is missing: set devin.orgId or $DEVIN_ORG_ID");
  }

  if (cfg.targets.length === 0 && cfg.discover.length === 0) {
    throw new ConfigError("Nothing to watch: set `targets` and/or `discover`");
  }

  const names = new Set<string>();
  for (const t of cfg.targets) {
    if (names.has(t.name)) throw new ConfigError(`Duplicate target name: ${t.name}`);
    names.add(t.name);
  }

  const basePolicy: Policy = { ...POLICY_DEFAULTS, ...stripUndefined(cfg.defaults.policy) };
  const targets: Target[] = cfg.targets.map(({ repo, repos, ...t }) => ({
    ...t,
    repos: normalizeRepos(t.name, repo, repos),
    policy: { ...basePolicy, ...stripUndefined(t.policy) },
    devin: { ...t.devin, tags: t.devin.tags ?? [`aikicker:${t.name}`] },
  }));
  for (const t of targets) {
    validateCheckRepos(t);
    if (t.policy.onSessionEnded === "create" && !t.goal.description && !t.devin.prompt) {
      throw new ConfigError(`Target ${t.name}: onSessionEnded: create needs goal.description or devin.prompt`);
    }
  }

  const discover: DiscoverRule[] = cfg.discover.map((r) => ({
    ...r,
    policy: { ...basePolicy, ...stripUndefined(r.policy) },
  }));

  const { defaults: _defaults, ...rest } = cfg;
  return { ...rest, devin: { ...cfg.devin, orgId }, targets, discover };
}

export async function loadConfig(path: string, env: NodeJS.ProcessEnv = process.env): Promise<Config> {
  let text: string;
  try {
    text = await readFile(path, "utf8");
  } catch (err) {
    throw new ConfigError(`Cannot read config file ${path}: ${(err as Error).message}`);
  }
  let raw: unknown;
  try {
    raw = parseYaml(text);
  } catch (err) {
    throw new ConfigError(`Cannot parse ${path} as YAML: ${(err as Error).message}`);
  }
  return parseConfig(raw, env);
}

function normalizeRepos(name: string, repo: string | undefined, repos: string[] | undefined): string[] {
  const all = [...(repo ? [repo] : []), ...(repos ?? [])];
  if (all.length === 0) throw new ConfigError(`Target ${name}: set \`repo\` or \`repos\``);
  const seen = new Map<string, string>();
  for (const r of all) if (!seen.has(r.toLowerCase())) seen.set(r.toLowerCase(), r);
  return [...seen.values()];
}

/** Every repo referenced by a check must belong to the target; ambiguous checks are rejected. */
function validateCheckRepos(t: Target): void {
  const known = new Set(t.repos.map((r) => r.toLowerCase()));
  t.goal.checks.forEach((c, i) => {
    const where = `Target ${t.name}, goal.checks[${i}] (${c.type})`;
    if (c.type === "command" || c.type === "llm" || c.type === "session") return;
    if (c.repo !== undefined && !known.has(c.repo.toLowerCase())) {
      throw new ConfigError(`${where}: repo ${c.repo} is not in the target's repos (${t.repos.join(", ")})`);
    }
    if (c.repo === undefined && t.repos.length > 1) {
      if (c.type === "file") throw new ConfigError(`${where}: set \`repo\` because the target has several repos`);
      if (c.number !== undefined) {
        throw new ConfigError(`${where}: \`number\` needs \`repo\` because the target has several repos`);
      }
    }
  });
}

function stripUndefined<T extends object>(obj: T): Partial<T> {
  return Object.fromEntries(Object.entries(obj).filter(([, v]) => v !== undefined)) as Partial<T>;
}
