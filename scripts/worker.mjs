#!/usr/bin/env node
// The built-in scheduler (migration 0068): every background job on its own timetable, so the platform runs
// without anyone starting jobs. One process; each minute it beats, works out which (job, slot) is due and
// claims it in scheduler_runs (never twice, never two at once, even with two workers), runs the job's scripts
// as child processes and records the outcome. A slot missed while the worker was down runs once when it is
// back; a failed run is retried with a growing pause up to the job's attempts.
//
//   npm run worker              # long-running (a VM, a container, systemd)
//   npm run worker:once         # one tick and exit (a platform cron "every minute")
//   node scripts/worker.mjs --list
//
// Kill switches stay where they were: MESSAGING_ENABLED, SHOP_WEBHOOKS_ENABLED, COMPETITOR_CRAWLER_ENABLED,
// OWNER_NOTIFICATIONS_ENABLED each keep their job idle. High-risk messages still wait for the owner (GR-07).
// Times are Asia/Tehran. Logs one line per run: no customer data.
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import pg from 'pg';
import { jobsDatabaseUrl } from './lib/jobs-db.mjs';
import { isMain } from './lib/is-main.mjs';

const TZ = 'Asia/Tehran';
const JOBS_DIR = path.join(path.dirname(fileURLToPath(import.meta.url)), 'jobs');

// The nightly chain in the order of `npm run job:nightly`: each step needs the ones before (snapshots first,
// suggestions last). A failing step stops the chain; the retry runs it again (every step is idempotent).
const NIGHTLY = ['expire-wallet', 'purge-idempotency', 'refresh-analytics', 'refresh-affinity', 'refresh-benchmark',
  'record-suggestion-outcomes', 'self-correction', 'accrue-loyalty', 'process-referrals', 'score-models', 'forecast-sales',
  'refresh-reports', 'calibrate-settings', 'queue-feedback', 'queue-birthdays', 'generate-suggestions', 'execute-suggestions', 'refresh-insights', 'accounting-autopilot', 'purge-history', 'audit-checkpoint'];

/**
 * The timetable. every: minutes between runs; daily: 'HH:MM'; weekly: { dow (0 = Sunday … 5 = Friday), at }.
 * attempts: tries per slot; timeout and backoff in minutes (the pause grows with each attempt).
 * window: how many minutes after its time a missed daily run may still start (none = any time until the next one).
 * okExit: exit codes that mean the job ran (default 0); health-check exits 3 when it found problems to report.
 */
export const TIMETABLE = [
  { job: 'growth-pulse', every: 30, steps: ['growth-pulse'], attempts: 2, timeout: 12, backoff: 3 },
  { job: 'publish-studio', every: 1, steps: ['publish-studio'], attempts: 1, timeout: 5 },
  { job: 'shop-events', every: 1, steps: ['process-shop-events'], attempts: 1, timeout: 10 },
  { job: 'outbox', every: 1, steps: ['send-outbox'], attempts: 1, timeout: 10 },
  { job: 'competitor-checks', every: 60, steps: ['competitor-checks'], attempts: 1, timeout: 50 },
  { job: 'nightly', daily: '00:40', steps: NIGHTLY, attempts: 3, timeout: 180, backoff: 20 },
  // a digest that could not go out by noon waits for tomorrow (never an SMS at night)
  { job: 'notify-owner', daily: '09:00', window: 180, steps: ['notify-owner'], attempts: 3, timeout: 10, backoff: 20 },
  // 0163: members who record sales on Bale, on an evening with no sale recorded (once each; not after 22:00)
  { job: 'remind-sales', daily: '20:30', window: 90, steps: ['remind-sales'], attempts: 2, timeout: 10, backoff: 15 },
  { job: 'train-models', weekly: { dow: 5, at: '03:00' }, steps: ['train-models'], attempts: 2, timeout: 240, backoff: 60 },
  { job: 'train-uplift', weekly: { dow: 5, at: '05:00' }, steps: ['train-uplift'], attempts: 2, timeout: 120, backoff: 60 },
  { job: 'purge-runs', daily: '05:30', builtin: 'purge', attempts: 2, timeout: 5, backoff: 30 },
  // last: it reports on what the jobs before it in the same tick just did
  // 0122: rebuilds today's snapshots of a store whose sales changed after the night (reuses them otherwise)
  { job: 'freshen-snapshots', every: 60, steps: ['freshen-snapshots'], attempts: 1, timeout: 30 },
  { job: 'health-check', every: 60, steps: ['health-check'], attempts: 1, timeout: 10, okExit: [0, 3] },
];

/** Wall-clock parts of an instant in Tehran. */
function local(at) {
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone: TZ, year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', weekday: 'short', hourCycle: 'h23' }).formatToParts(at).map((x) => [x.type, x.value]));
  const dow = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'].indexOf(p.weekday);
  return { date: `${p.year}-${p.month}-${p.day}`, minutes: Number(p.hour) * 60 + Number(p.minute), dow };
}
const hm = (s) => { const [h, m] = s.split(':').map(Number); return h * 60 + m; };
/** YYYY-MM-DD shifted by n days (calendar arithmetic on the date only). */
const addDays = (date, n) => new Date(Date.parse(`${date}T00:00:00Z`) + n * 864e5).toISOString().slice(0, 10);

/**
 * The slot due at `at`: the latest occurrence of the job at or before that moment (Tehran time).
 * every N: the N-minute bucket ('2026-10-21T22:30Z'); daily: the date (null when past its window); weekly: 'W' + the date of that weekday.
 */
export function slotFor(spec, at) {
  if (spec.every) {
    const m = Math.floor(at.getTime() / 60000 / spec.every) * spec.every;
    return new Date(m * 60000).toISOString().slice(0, 16) + 'Z';
  }
  const l = local(at);
  if (spec.daily) {
    const today = l.minutes >= hm(spec.daily);
    const late = today ? l.minutes - hm(spec.daily) : l.minutes + 1440 - hm(spec.daily);
    if (spec.window !== undefined && late > spec.window) return null;
    return today ? l.date : addDays(l.date, -1);
  }
  const back = (l.dow - spec.weekly.dow + 7) % 7;
  const days = back === 0 && l.minutes < hm(spec.weekly.at) ? 7 : back;
  return 'W' + addDays(l.date, -days);
}

// the job processes running now: stopped with the worker (their runs are recorded as failed, retried later)
const children = new Set();
let stopping = false;

/** Run one script of scripts/jobs as a child process; resolves { code, note } (note: the last stderr line, trimmed). */
function runScript(name, timeoutMin) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [path.join(JOBS_DIR, `${name}.mjs`)], { env: process.env, stdio: ['ignore', 'inherit', 'pipe'] });
    children.add(child);
    let err = '';
    child.stderr.on('data', (d) => { process.stderr.write(d); err = (err + d).slice(-2000); });
    const timer = setTimeout(() => { err += `\ntimeout after ${timeoutMin} min`; child.kill('SIGTERM'); }, timeoutMin * 60000);
    child.on('close', (code, signal) => {
      children.delete(child);
      clearTimeout(timer);
      if (stopping) err += '\nstopped with the worker';
      const last = err.trim().split('\n').filter(Boolean).pop() ?? '';
      resolve({ code: code ?? (signal ? 128 : 1), note: last ? `${name}: ${last}`.slice(0, 300) : null });
    });
  });
}

/** One statement as app_worker in its own transaction. */
async function asWorker(client, sql, params) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    const r = await client.query(sql, params);
    await client.query('COMMIT');
    return r.rows[0];
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function runJob(client, spec, slot) {
  const claim = await asWorker(client, 'SELECT public.scheduler_claim($1, $2, $3, make_interval(mins => $4), make_interval(mins => $5)) AS n',
    [spec.job, slot, spec.attempts, spec.timeout, spec.backoff ?? 5]);
  if (!claim.n) return null;
  const t0 = Date.now();
  const okExit = spec.okExit ?? [0];
  let res = { code: 0, note: null };
  if (spec.builtin === 'purge') {
    const r = await asWorker(client, 'SELECT public.scheduler_purge() AS n');
    res.note = `removed ${r.n}`;
  } else {
    for (const step of spec.steps) {
      res = await runScript(step, spec.timeout);
      if (!okExit.includes(res.code)) break;
    }
  }
  const ok = okExit.includes(res.code);
  await asWorker(client, 'SELECT public.scheduler_finish($1, $2, $3, $4, $5)', [spec.job, slot, ok, res.code, res.note]);
  console.log(`${ok ? '✓' : '✗'} ${spec.job} [${slot}] attempt ${claim.n} in ${Math.round((Date.now() - t0) / 1000)} s${res.code ? ` (exit ${res.code})` : ''}`);
  return ok;
}

/**
 * One tick: beat, then every due job in timetable order, one after another (the database is shared with the app).
 * Ticks start every minute even while an earlier one is still busy with a long job: the claim keeps a job from
 * running twice, so the minute jobs and the heartbeat go on during a long nightly run.
 */
export async function tick(client, at = new Date(), timetable = TIMETABLE) {
  // the heartbeat says how often ticks come (0114): a worker started every N minutes by an outside timer is not "stopped"
  await asWorker(client, "SELECT public.scheduler_finish('_worker', 'heartbeat', true, 0, $1)", [`tick:${tickMinutes()}`]);
  // The database claims one slot per hour. A missing migration or failed scan must not delay the other jobs.
  try {
    const ready = await asWorker(client, "SELECT to_regprocedure('public.support_scan()') IS NOT NULL AS ready");
    if (ready?.ready) await asWorker(client, 'SELECT public.support_scan()');
  } catch (e) { console.error('support scan failed', e.code); }
  const ran = [];
  for (const spec of timetable) {
    if (stopping) break;
    const slot = slotFor(spec, at);
    if (!slot) continue;
    const ok = await runJob(client, spec, slot);
    if (ok !== null) ran.push({ job: spec.job, ok });
  }
  return ran;
}

/** Minutes between ticks: 1 for the long-running worker; WORKER_TICK_MINUTES (1-120) when an outside timer runs --once. */
export function tickMinutes(env = process.env, once = process.argv.includes('--once')) {
  const n = Number(env.WORKER_TICK_MINUTES);
  return once && Number.isInteger(n) && n >= 1 && n <= 120 ? n : 1;
}

const MAX_TICKS = 4;   // ticks in flight at most (a database that hangs must not pile them up)

/** One tick with its own connection. */
async function runTick() {
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  try {
    await client.connect();
    await tick(client);
    return true;
  } catch (e) {
    console.error(`worker: tick failed: ${e.message}`);
    return false;
  } finally {
    await client.end().catch(() => {});
  }
}

/** --health (container health check): exit 0 when the heartbeat is at most 3 minutes old. */
async function health() {
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  try {
    const hb = await asWorker(client, 'SELECT public.scheduler_heartbeat() AS h');
    const m = hb.h.minutes_since;
    console.log(`worker heartbeat: ${m === null ? 'never' : `${m} min ago`}${hb.h.failing.length ? `; failing: ${hb.h.failing.join(', ')}` : ''}`);
    // 3 minutes for the long-running worker; a worker started by an outside timer every N minutes: its 3N + 5 less the 5
    const limit = Number(hb.h.stale_after ?? 15) > 15 ? Number(hb.h.stale_after) - 5 : 3;
    return m !== null && Number(m) <= limit;
  } finally {
    await client.end();
  }
}

async function main() {
  if (process.argv.includes('--list')) {
    const now = new Date();
    for (const s of TIMETABLE) console.log(`${s.job.padEnd(18)} ${s.every ? `every ${s.every} min` : s.daily ? `daily ${s.daily}` : `weekly ${s.weekly.dow}@${s.weekly.at}`}  slot now: ${slotFor(s, now) ?? '— (outside its window)'}`);
    return;
  }
  if (process.argv.includes('--health')) {
    process.exitCode = (await health()) ? 0 : 1;
    return;
  }
  const once = process.argv.includes('--once');
  console.log(`worker: started (${once ? 'one tick' : 'every minute'}; ${TIMETABLE.length} jobs; ${TZ})`);
  if (once) {
    if (!(await runTick())) process.exitCode = 1;
    return;
  }
  const inflight = new Set();
  let wake = () => {};
  for (const sig of ['SIGINT', 'SIGTERM']) {
    process.on(sig, () => {
      if (stopping) return;
      stopping = true;
      console.log(`worker: ${sig}: stopping ${children.size} running job(s); their runs are retried later`);
      for (const c of children) c.kill('SIGTERM');
      wake();
    });
  }
  while (!stopping) {
    if (inflight.size < MAX_TICKS) {
      const t = runTick().finally(() => inflight.delete(t));
      inflight.add(t);
    } else {
      console.error(`worker: ${inflight.size} ticks still busy; skipping this minute`);
    }
    // until the next whole minute, or a stop signal
    await new Promise((r) => { wake = r; setTimeout(r, Math.max(1000, 60000 - (Date.now() % 60000))); });
  }
  await Promise.allSettled([...inflight]);
  console.log('worker: stopped');
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ worker: ${e.message}`); process.exit(1); });
