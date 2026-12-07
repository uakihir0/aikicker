#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { appendFile } from "node:fs/promises";
import { parseArgs } from "node:util";
import { shellRunner } from "./checks.ts";
import { type Config, ConfigError, loadConfig } from "./config.ts";
import { DevinClient } from "./devin/client.ts";
import { type TargetOutcome, runOnce } from "./engine/runner.ts";
import { GitHubClient } from "./github/client.ts";
import { OpenCodeGoLlm } from "./llm/opencode.ts";
import { DiscordNotifier } from "./notify/discord.ts";
import { LogNotifier, type Notifier } from "./notify/notifier.ts";
import { loadState, saveState } from "./state.ts";
import { acquireLock, formatDuration, LockError, localTimestamp, parseInterval, watchLoop } from "./watch.ts";

const USAGE = `aikicker — keep cloud AI coding agents moving toward their goals

Usage:
  aikicker run [options]       Run one monitoring tick over all targets
  aikicker watch [options]     Run a tick now and then periodically, until Ctrl-C
  aikicker validate [options]  Validate the config file and exit

Options:
  -c, --config <path>   Config file (default: aikicker.yaml)
  -s, --state <path>    State file (default: .aikicker/state.json)
  -t, --target <name>   Only process this target (repeatable)
  -i, --interval <d>    watch: time between ticks, e.g. 90s, 15m, 1h (default: 15m)
      --dry-run         Evaluate and decide, but do not message Devin, Discord, or save state
  -h, --help            Show this help

Environment:
  DEVIN_API_KEY         Devin service user key (cog_...)          [required for run]
  DEVIN_ORG_ID          Devin organization ID (if not in config)
  GITHUB_TOKEN          GitHub token with read access to target repositories
                        (falls back to \`gh auth token\` when unset)
  OPENCODE_API_KEY      OpenCode Go API key (used for llm checks and triage)
  DISCORD_BOT_TOKEN     Discord bot token (when notify.discord is configured)
`;

function log(msg: string): void {
  process.stderr.write(`${localTimestamp()} ${msg}\n`);
}

async function main(argv: string[]): Promise<number> {
  const { values, positionals } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      config: { type: "string", short: "c", default: "aikicker.yaml" },
      state: { type: "string", short: "s", default: ".aikicker/state.json" },
      target: { type: "string", short: "t", multiple: true },
      interval: { type: "string", short: "i", default: "15m" },
      "dry-run": { type: "boolean", default: false },
      help: { type: "boolean", short: "h", default: false },
    },
  });

  const command = positionals[0];
  if (values.help || !command) {
    process.stdout.write(USAGE);
    return values.help ? 0 : 2;
  }

  if (command === "validate") {
    const config = await loadConfig(values.config);
    const rules = config.discover.map((r) => [r.titlePrefix && `title starts with "${r.titlePrefix}"`, r.repos && `repos: ${r.repos.join(" / ")}`].filter(Boolean).join(", "));
    process.stdout.write(`OK: ${config.targets.length} target(s)${config.targets.length ? `: ${config.targets.map((t) => t.name).join(", ")}` : ""}\n`);
    for (const r of rules) process.stdout.write(`    discover: ${r}\n`);
    return 0;
  }
  if (command !== "run" && command !== "watch") {
    process.stderr.write(`Unknown command: ${command}\n\n${USAGE}`);
    return 2;
  }

  const opts: TickOptions = {
    configPath: values.config,
    statePath: values.state,
    only: values.target,
    dryRun: values["dry-run"],
  };
  const intervalMs = command === "watch" ? parseIntervalOption(values.interval) : 0;

  // Fail fast on config / credential problems before taking the lock.
  await prepare(opts);
  const release = await acquireLock(`${values.state}.lock`);
  try {
    if (command === "run") {
      const outcomes = await tick(opts);
      await writeStepSummary(outcomes, opts.dryRun);
      return outcomes.some((o) => o.action === "error") ? 1 : 0;
    }
    return await watch(opts, intervalMs);
  } finally {
    await release();
  }
}

interface TickOptions {
  configPath: string;
  statePath: string;
  only: string[] | undefined;
  dryRun: boolean;
}

/** Load the config and build API clients. Throws ConfigError on problems. */
async function prepare(opts: TickOptions) {
  const config = await loadConfig(opts.configPath);
  // Discovered targets are only known at run time, so names cannot be checked up front then.
  const unknown = (opts.only ?? []).filter((n) => !config.targets.some((t) => t.name === n));
  if (unknown.length > 0 && config.discover.length === 0) throw new ConfigError(`Unknown target(s): ${unknown.join(", ")}`);

  const env = process.env;
  const deps = {
    devin: new DevinClient({
      baseUrl: config.devin.baseUrl,
      orgId: config.devin.orgId,
      apiKey: requireEnv("DEVIN_API_KEY"),
    }),
    github: new GitHubClient({ token: githubToken() }),
    llm: new OpenCodeGoLlm({
      apiKey: env.OPENCODE_API_KEY || undefined,
      model: config.llm.model,
      baseUrl: config.llm.baseUrl,
      effort: config.llm.effort,
      jsonSchema: config.llm.jsonSchema,
    }),
    notifier: buildNotifier(config),
    runCommand: shellRunner,
    log,
  };
  return { config, deps };
}

/** One monitoring tick: (re)load config and state, process targets, save state. */
async function tick(opts: TickOptions): Promise<TargetOutcome[]> {
  const { config, deps } = await prepare(opts);
  const state = await loadState(opts.statePath);
  const outcomes = await runOnce(config, state, deps, { dryRun: opts.dryRun, only: opts.only });
  if (!opts.dryRun) await saveState(opts.statePath, state);
  return outcomes;
}

async function watch(opts: TickOptions, intervalMs: number): Promise<number> {
  const controller = new AbortController();
  const onSignal = (sig: NodeJS.Signals) => {
    if (controller.signal.aborted) {
      log(`${sig} again: exiting immediately`);
      process.exit(130);
    }
    log(`${sig} received: stopping after the current tick (press again to force)`);
    controller.abort();
  };
  process.on("SIGINT", onSignal);
  process.on("SIGTERM", onSignal);

  log(`watching ${opts.configPath} every ${formatDuration(intervalMs)}${opts.dryRun ? " (dry-run)" : ""}`);
  let n = 0;
  try {
    await watchLoop({
      intervalMs,
      signal: controller.signal,
      log,
      tick: async () => {
        n += 1;
        log(`--- tick #${n} ---`);
        const outcomes = await tick(opts); // config is re-read on every tick
        const errors = outcomes.filter((o) => o.action === "error").length;
        log(`tick #${n} done: ${outcomes.length} target(s)${errors ? `, ${errors} error(s)` : ""}`);
      },
    });
  } finally {
    process.off("SIGINT", onSignal);
    process.off("SIGTERM", onSignal);
  }
  log("stopped");
  return 0;
}

function parseIntervalOption(text: string): number {
  let ms: number;
  try {
    ms = parseInterval(text);
  } catch (err) {
    throw new ConfigError((err as Error).message);
  }
  if (ms < 60_000) throw new ConfigError(`--interval must be at least 1m (got ${text})`);
  return ms;
}

let ghTokenCache: { token: string | undefined } | undefined;

/** $GITHUB_TOKEN / $GH_TOKEN, else the token of a logged-in GitHub CLI (`gh auth token`). */
function githubToken(): string | undefined {
  const fromEnv = process.env.GITHUB_TOKEN || process.env.GH_TOKEN;
  if (fromEnv) return fromEnv;
  if (!ghTokenCache) {
    let token: string | undefined;
    try {
      token = execFileSync("gh", ["auth", "token"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim() || undefined;
    } catch {
      token = undefined;
    }
    ghTokenCache = { token };
    log(token ? "GITHUB_TOKEN is not set; using the GitHub CLI token (gh auth token)" : "WARNING: no GitHub token; only public repositories can be read (60 requests/hour)");
  }
  return ghTokenCache.token;
}

let warnedOpenThreads = false;

function buildNotifier(config: Config): Notifier {
  const discord = config.notify.discord;
  if (!discord) return new LogNotifier(log);
  if (discord.allowedUserIds.length === 0 && !warnedOpenThreads) {
    warnedOpenThreads = true;
    log("WARNING: notify.discord.allowedUserIds is empty; anyone who can post in the escalation threads can instruct Devin.");
  }
  return new DiscordNotifier({
    token: requireEnv("DISCORD_BOT_TOKEN"),
    channelId: discord.channelId,
    allowedUserIds: discord.allowedUserIds,
    mention: discord.mention,
  });
}

function requireEnv(name: string): string {
  const v = process.env[name];
  if (!v) throw new ConfigError(`Environment variable ${name} is required`);
  return v;
}

/** Append a Markdown summary to the GitHub Actions job summary, when available. */
async function writeStepSummary(outcomes: TargetOutcome[], dryRun: boolean): Promise<void> {
  const path = process.env.GITHUB_STEP_SUMMARY;
  if (!path) return;
  const esc = (s: string) => s.replace(/\|/g, "\\|").replace(/\n/g, "<br>");
  const lines = [
    `## aikicker${dryRun ? " (dry-run)" : ""}`,
    "",
    "| Target | Action | Reason | Session |",
    "| --- | --- | --- | --- |",
    ...outcomes.map(
      (o) => `| ${o.target} | ${o.action} | ${esc(o.reason)} | ${o.sessionUrl ? `[open](${o.sessionUrl})` : "-"} |`,
    ),
    "",
  ];
  for (const o of outcomes.filter((x) => x.checks.length > 0)) {
    lines.push(`<details><summary>${o.target}: checks</summary>`, "");
    for (const c of o.checks) {
      lines.push(`- ${c.passed === null ? "⏭️" : c.passed ? "✅" : "❌"} **${esc(c.label)}** — ${esc(c.detail)}`);
    }
    lines.push("", "</details>", "");
  }
  await appendFile(path, `${lines.join("\n")}\n`);
}

main(process.argv.slice(2)).then(
  (code) => {
    process.exitCode = code;
  },
  (err: unknown) => {
    if (err instanceof ConfigError || err instanceof LockError) {
      process.stderr.write(`${err.message}\n`);
      process.exitCode = 2;
    } else {
      process.stderr.write(`${(err as Error).stack ?? String(err)}\n`);
      process.exitCode = 1;
    }
  },
);
