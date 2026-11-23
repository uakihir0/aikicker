import assert from "node:assert/strict";
import { mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { acquireLock, formatDuration, LockError, parseInterval, sleepUntil, watchLoop } from "../src/watch.ts";

test("parseInterval", () => {
  assert.equal(parseInterval("15m"), 15 * 60_000);
  assert.equal(parseInterval("90s"), 90_000);
  assert.equal(parseInterval("1h30m"), 90 * 60_000);
  assert.equal(parseInterval("10"), 10 * 60_000);
  assert.throws(() => parseInterval("soon"), /Invalid interval/);
  assert.throws(() => parseInterval("5m later"), /Invalid interval/);
});

test("formatDuration", () => {
  assert.equal(formatDuration(15 * 60_000), "15m");
  assert.equal(formatDuration(90 * 60_000 + 5000), "1h30m5s");
  assert.equal(formatDuration(0), "0s");
});

test("lock is exclusive, released, and taken over when stale", async () => {
  const dir = await mkdtemp(join(tmpdir(), "aikicker-lock-"));
  const path = join(dir, "state.json.lock");

  const release = await acquireLock(path);
  await assert.rejects(acquireLock(path, process.pid + 1), LockError); // our pid is alive
  await release();
  const again = await acquireLock(path, 4242);
  await again();

  // Stale lock from a PID that does not exist.
  await writeFile(path, "999999\n");
  const takeover = await acquireLock(path);
  assert.equal((await readFile(path, "utf8")).trim(), String(process.pid));
  await takeover();
});

test("watchLoop ticks at a fixed rate, survives errors, and stops on abort", async () => {
  let clock = 0;
  const controller = new AbortController();
  const ticks: number[] = [];
  const logs: string[] = [];
  await watchLoop({
    intervalMs: 1000,
    signal: controller.signal,
    log: (m) => logs.push(m),
    now: () => clock,
    sleep: async (deadline) => {
      clock = deadline;
    },
    tick: async () => {
      ticks.push(clock);
      clock += 300; // the tick itself takes time
      if (ticks.length === 2) throw new Error("boom");
      if (ticks.length === 3) controller.abort();
    },
  });
  assert.deepEqual(ticks, [0, 1000, 2000]);
  assert.ok(logs.some((l) => l === "tick failed: boom"));
});

test("a tick longer than the interval is followed immediately by the next one", async () => {
  let clock = 0;
  const controller = new AbortController();
  const ticks: number[] = [];
  await watchLoop({
    intervalMs: 1000,
    signal: controller.signal,
    log: () => {},
    now: () => clock,
    sleep: async (deadline) => {
      clock = Math.max(clock, deadline);
    },
    tick: async () => {
      ticks.push(clock);
      clock += 2500;
      if (ticks.length === 2) controller.abort();
    },
  });
  assert.deepEqual(ticks, [0, 2500]);
});

test("sleepUntil follows the wall clock and returns early on abort", async () => {
  let clock = 0;
  await sleepUntil(1_000_000, new AbortController().signal, () => (clock += 600_000)); // clock jumps (system sleep)
  const c = new AbortController();
  const started = Date.now();
  setTimeout(() => c.abort(), 20);
  await sleepUntil(Date.now() + 60_000, c.signal);
  assert.ok(Date.now() - started < 5000);
});
