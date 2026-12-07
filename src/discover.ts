import type { Config, DiscoverRule, Target } from "./config.ts";
import type { DevinSession } from "./devin/client.ts";
import { parsePrUrls } from "./github/client.ts";
import type { State } from "./state.ts";

/**
 * Repositories a session works on. Devin's API does not return them, so they
 * are taken from the pull requests the session opened (sorted, de-duplicated).
 */
export function sessionRepos(session: DevinSession): string[] {
  const seen = new Map<string, string>();
  for (const { repo } of parsePrUrls(session.pull_requests.map((p) => p.pr_url))) {
    if (!seen.has(repo.toLowerCase())) seen.set(repo.toLowerCase(), repo);
  }
  return [...seen.values()].sort((a, b) => a.localeCompare(b));
}

export function matchesRule(rule: DiscoverRule, session: DevinSession): boolean {
  if (rule.titlePrefix !== undefined && !(session.title ?? "").startsWith(rule.titlePrefix)) return false;
  if (rule.repos !== undefined) {
    const repos = new Set(sessionRepos(session).map((r) => r.toLowerCase()));
    if (!rule.repos.some((r) => repos.has(r.toLowerCase()))) return false;
  }
  return true;
}

/**
 * Turn the sessions matched by `config.discover` into targets. Sessions that a
 * static target already pins by sessionId are left to that target.
 *
 * Target names are stable across ticks: a session keeps the name it has in
 * the state file (the most recently checked entry); a new one is named after its title (without the prefix),
 * falling back to the session ID on collisions.
 */
export function discoverTargets(config: Config, sessions: DevinSession[], state: State): Target[] {
  if (config.discover.length === 0) return [];
  const pinned = new Set(config.targets.flatMap((t) => (t.devin.sessionId ? [t.devin.sessionId] : [])));
  const taken = new Set(config.targets.map((t) => t.name));

  const matched: { session: DevinSession; rule: DiscoverRule }[] = [];
  // Oldest first, so that an older session keeps the plain name on collisions.
  for (const session of [...sessions].sort((a, b) => a.created_at - b.created_at)) {
    if (session.is_archived || pinned.has(session.session_id)) continue;
    const rule = config.discover.find((r) => matchesRule(r, session));
    if (rule) matched.push({ session, rule });
  }

  // Several state entries may point at one session (e.g. a renamed target): take the most recently used.
  const known = new Map<string, string>();
  const entries = Object.entries(state.targets).sort(([, a], [, b]) => (b.lastCheckedAt ?? "").localeCompare(a.lastCheckedAt ?? ""));
  for (const [name, ts] of entries) {
    if (ts.sessionId && !taken.has(name) && !known.has(ts.sessionId)) known.set(ts.sessionId, name);
  }
  const names = new Map<string, string>();
  for (const { session } of matched) {
    const name = known.get(session.session_id);
    if (name && !taken.has(name)) {
      names.set(session.session_id, name);
      taken.add(name);
    }
  }
  for (const { session, rule } of matched) {
    if (names.has(session.session_id)) continue;
    const id = session.session_id;
    const slug = slugify((session.title ?? "").slice(rule.titlePrefix?.length ?? 0));
    const candidates = slug ? [slug, `${slug}-${id.slice(0, 8)}`, `${slug}-${id}`] : [id];
    const name = candidates.find((c) => !taken.has(c)) ?? id;
    names.set(id, name);
    taken.add(name);
  }

  return matched.map(({ session, rule }) => ({
    name: names.get(session.session_id)!,
    repos: sessionRepos(session),
    goal: { checks: [] },
    devin: { sessionId: session.session_id, tags: [] },
    policy: rule.policy,
    enabled: true,
  }));
}

function slugify(text: string): string {
  return text
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "");
}
