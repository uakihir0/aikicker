import { mkdir, open, readFile, rm } from "node:fs/promises";
import { dirname } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

/** Parse durations like "90s", "15m", "1h", "1h30m"; a bare number means minutes. */
export function parseInterval(text: string): number {
  const s = text.trim().toLowerCase();
  if (/^\d+(\.\d+)?$/.test(s)) return Number(s) * 60_000;
  const re = /(\d+(?:\.\d+)?)(h|m|s)/g;
  let total = 0;
  let consumed = 0;
  for (const m of s.matchAll(re)) {
    total += Number(m[1]) * { h: 3_600_000, m: 60_000, s: 1000 }[m[2] as "h" | "m" | "s"];
    consumed += m[0].length;
  }
  if (consumed === 0 || consumed !== s.length) {
    throw new Error(`Invalid interval "${text}" (use e.g. 90s, 15m, 1h, 1h30m)`);
  }
  return total;
}

export function formatDuration(ms: number): string {
  const totalSec = Math.round(ms / 1000);
  const h = Math.floor(totalSec / 3600);
  const m = Math.floor((totalSec % 3600) / 60);
  const s = totalSec % 60;
  return [h ? `${h}h` : "", m ? `${m}m` : "", s || (!h && !m) ? `${s}s` : ""].join("");
}

/** Local time as "YYYY-MM-DD HH:MM:SS". */
export function localTimestamp(ms: number = Date.now()): string {
  return new Date(ms).toLocaleString("sv-SE");
}

export class LockError extends Error {
  override name = "LockError";
}

/**
 * Take an exclusive lock file holding our PID, so that `watch` and `run`
 * never process the same state file concurrently. A lock left behind by a
 * dead process is taken over. Returns a release function.
 */
export async function acquireLock(path: string, pid: number = process.pid): Promise<() => Promise<void>> {
  await mkdir(dirname(path), { recursive: true });
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fh = await open(path, "wx");
      await fh.writeFile(`${pid}\n`);
      await fh.close();
      return async () => {
        const owner = await readLockPid(path);
        if (owner === pid) await rm(path, { force: true });
      };
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "EEXIST") throw err;
      const owner = await readLockPid(path);
      if (owner !== null && owner !== pid && isAlive(owner)) {
        throw new LockError(`Another aikicker process (pid ${owner}) is using this state file (lock: ${path})`);
      }
      await rm(path, { force: true }); // stale lock
    }
  }
  throw new LockError(`Could not acquire lock ${path}`);
}

async function readLockPid(path: string): Promise<number | null> {
  try {
    const n = Number.parseInt((await readFile(path, "utf8")).trim(), 10);
    return Number.isFinite(n) ? n : null;
  } catch {
    return null;
  }
}

function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === "EPERM";
  }
}

/**
 * Sleep until a wall-clock deadline. Waits in short slices and re-checks the
 * clock, so a laptop that slept through the deadline ticks right after waking
 * (plain timers on macOS do not advance while the system sleeps).
 * Resolves early when `signal` is aborted.
 */
export async function sleepUntil(deadline: number, signal: AbortSignal, now: () => number = Date.now): Promise<void> {
  while (!signal.aborted) {
    const remaining = deadline - now();
    if (remaining <= 0) return;
    try {
      await delay(Math.min(remaining, 30_000), undefined, { signal });
    } catch {
      return; // aborted
    }
  }
}

export interface WatchOptions {
  intervalMs: number;
  /** One monitoring tick. Errors are logged and do not stop the loop. */
  tick: () => Promise<void>;
  signal: AbortSignal;
  log: (msg: string) => void;
  now?: () => number;
  sleep?: (deadline: number, signal: AbortSignal) => Promise<void>;
}

/** Run `tick` at a fixed rate (measured from the start of each tick) until aborted. */
export async function watchLoop(opts: WatchOptions): Promise<void> {
  const now = opts.now ?? Date.now;
  const sleep = opts.sleep ?? ((d: number, s: AbortSignal) => sleepUntil(d, s, now));
  while (!opts.signal.aborted) {
    const started = now();
    try {
      await opts.tick();
    } catch (err) {
      opts.log(`tick failed: ${(err as Error).message}`);
    }
    if (opts.signal.aborted) break;
    const next = Math.max(started + opts.intervalMs, now());
    opts.log(`next tick at ${localTimestamp(next)} (in ${formatDuration(next - now())})`);
    await sleep(next, opts.signal);
  }
}
