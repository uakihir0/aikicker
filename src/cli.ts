#!/usr/bin/env node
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

const USAGE = `aikicker — keep cloud AI coding agents moving toward their goals

Usage:
  aikicker run [options]       Run one monitoring tick over all targets
  aikicker validate [options]  Validate the config file and exit

Options:
  -c, --config <path>   Config file (default: aikicker.yaml)
  -s, --state <path>    State file (default: .aikicker/state.json)
  -t, --target <name>   Only process this target (repeatable)
      --dry-run         Evaluate and decide, but do not message Devin, Discord, or save state
  -h, --help            Show this help

Environment:
  DEVIN_API_KEY         Devin service user key (cog_...)          [required for run]
  DEVIN_ORG_ID          Devin organization ID (if not in config)
  GITHUB_TOKEN          GitHub token with read access to target repositories
  OPENCODE_API_KEY      OpenCode Go API key (used for llm checks and triage)
  DISCORD_BOT_TOKEN     Discord bot token (when notify.discord is configured)
`;

function log(msg: string): void {
  process.stderr.write(`${new Date().toISOString()} ${msg}\n`);
}

async function main(argv: string[]): Promise<number> {
  const { values, positionals } = parseArgs({
    args: argv,
    allowPositionals: true,
    options: {
      config: { type: "string", short: "c", default: "aikicker.yaml" },
      state: { type: "string", short: "s", default: ".aikicker/state.json" },
      target: { type: "string", short: "t", multiple: true },
      "dry-run": { type: "boolean", default: false },
      help: { type: "boolean", short: "h", default: false },
    },
  });

  const command = positionals[0];
  if (values.help || !command) {
    process.stdout.write(USAGE);
    return values.help ? 0 : 2;
  }

  const config = await loadConfig(values.config);

  if (command === "validate") {
    process.stdout.write(`OK: ${config.targets.length} target(s): ${config.targets.map((t) => t.name).join(", ")}\n`);
    return 0;
  }
  if (command !== "run") {
    process.stderr.write(`Unknown command: ${command}\n\n${USAGE}`);
    return 2;
  }

  const unknown = (values.target ?? []).filter((n) => !config.targets.some((t) => t.name === n));
  if (unknown.length > 0) throw new ConfigError(`Unknown target(s): ${unknown.join(", ")}`);

  const env = process.env;
  const devinKey = requireEnv("DEVIN_API_KEY");
  const deps = {
    devin: new DevinClient({ baseUrl: config.devin.baseUrl, orgId: config.devin.orgId, apiKey: devinKey }),
    github: new GitHubClient({ token: env.GITHUB_TOKEN ?? env.GH_TOKEN }),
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

  const dryRun = values["dry-run"];
  const state = await loadState(values.state);
  const outcomes = await runOnce(config, state, deps, { dryRun, only: values.target });
  if (!dryRun) await saveState(values.state, state);

  await writeStepSummary(outcomes, dryRun);
  return outcomes.some((o) => o.action === "error") ? 1 : 0;
}

function buildNotifier(config: Config): Notifier {
  const discord = config.notify.discord;
  if (!discord) return new LogNotifier(log);
  if (discord.allowedUserIds.length === 0) {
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
    if (err instanceof ConfigError) {
      process.stderr.write(`${err.message}\n`);
      process.exitCode = 2;
    } else {
      process.stderr.write(`${(err as Error).stack ?? String(err)}\n`);
      process.exitCode = 1;
    }
  },
);
