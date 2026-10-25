#!/usr/bin/env node
// Backup restore drill (docs/operations.md): a backup counts only once it has been restored and checked.
// Restores a dump into an EMPTY scratch database and checks what the app depends on:
// every migration, RLS on every table, the login roles, the audit chains, and (with the source) row counts.
//
//   RESTORE_DATABASE_URL=postgres://…/bi_restore_test npm run ops:restore-check -- --dump backup.dump
//   RESTORE_DATABASE_URL=… npm run ops:restore-check -- --dump-now        # pg_dump DATABASE_URL first (the full drill)
//
// Needs pg_dump / pg_restore (the same major version as the server) and a restoring login that may set object owners
// (a superuser, or the provider's restore). Never touches the source but to read it.
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import pg from 'pg';
import { isMain } from './lib/is-main.mjs';

const arg = (k) => { const i = process.argv.indexOf(k); return i >= 0 ? process.argv[i + 1] : undefined; };

/** The target must be a different, scratch database (pure, tested). */
export function targetProblem(source, target) {
  let s, t;
  try { t = new URL(target); } catch { return 'RESTORE_DATABASE_URL is not a URL'; }
  if (!/(restore|test|scratch|drill)/i.test(t.pathname.slice(1))) return 'the restore database name must contain restore, test, scratch or drill';
  if (source) {
    try { s = new URL(source); } catch { return null; }
    if (s.hostname === t.hostname && (s.port || '5432') === (t.port || '5432') && s.pathname === t.pathname) return 'the restore database is the source database';
  }
  return null;
}

/** Tables whose row counts differ between source and restore (pure, tested). */
export function countDiffs(source, restored) {
  const out = [];
  for (const [table, n] of Object.entries(source)) if (restored[table] !== n) out.push({ table, source: n, restored: restored[table] ?? null });
  return out;
}

const COUNTS = `SELECT c.relname AS t FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind = 'r' ORDER BY 1`;
async function rowCounts(client) {
  const out = {};
  for (const { t } of (await client.query(COUNTS)).rows) out[t] = Number((await client.query(`SELECT count(*) AS n FROM public.${client.escapeIdentifier(t)}`)).rows[0].n);
  return out;
}

function run(cmd, args) {
  const r = spawnSync(cmd, args, { encoding: 'utf8' });
  if (r.error) throw new Error(`${cmd} not found (install the PostgreSQL client tools)`);
  return r;
}

async function main() {
  const source = process.env.DATABASE_URL?.trim();
  const target = process.env.RESTORE_DATABASE_URL?.trim();
  const problem = !target ? 'set RESTORE_DATABASE_URL (an empty scratch database)' : targetProblem(source, target);
  if (problem) { console.error(`❌ ${problem}`); process.exit(2); }
  const checks = [];
  const add = (ok, text) => { checks.push({ ok, text }); console.log(`${ok ? '✓' : '✗'} ${text}`); };

  const t = new pg.Client({ connectionString: target });
  await t.connect();
  const tmp = mkdtempSync(path.join(tmpdir(), 'restore-'));
  try {
    const existing = Number((await t.query("SELECT count(*) AS n FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind = 'r'")).rows[0].n);
    if (existing > 0) { console.error('❌ the restore database is not empty; create a fresh one'); process.exit(2); }

    let dump = arg('--dump');
    if (process.argv.includes('--dump-now')) {
      if (!source) { console.error('❌ --dump-now needs DATABASE_URL (the source)'); process.exit(2); }
      dump = path.join(tmp, 'now.dump');
      const t0 = Date.now();
      const d = run('pg_dump', ['-Fc', '-f', dump, source]);
      add(d.status === 0, `pg_dump of the source (${((Date.now() - t0) / 1000).toFixed(1)} s)${d.status ? `: ${d.stderr.trim().split('\n').at(-1)}` : ''}`);
      if (d.status) process.exit(1);
    }
    if (!dump) { console.error('❌ give --dump <file> or --dump-now'); process.exit(2); }

    // owners and GRANTs are restored as they were (SECURITY DEFINER functions must stay owned by app_definer), so the
    // roles must exist in the target cluster and the restoring login must be allowed to set those owners
    const roles = (await t.query("SELECT rolname FROM pg_roles WHERE rolname IN ('authenticated', 'anon', 'app_definer', 'app_worker', 'app_public_actions', 'app_runtime', 'app_jobs')")).rows.map((r) => r.rolname);
    add(roles.length === 7, `the app's roles exist in the target cluster (${roles.length} of 7)${roles.length < 7 ? ' — on a new cluster run npm run db:shim and npm run migrate on an empty database once, or create the roles' : ''}`);

    const t0 = Date.now();
    const r = run('pg_restore', ['--exit-on-error', '-d', target, dump]);
    add(r.status === 0, `pg_restore (${((Date.now() - t0) / 1000).toFixed(1)} s)${r.status ? `: ${r.stderr.trim().split('\n').slice(-2).join(' ')}` : ''}`);
    if (r.status) process.exit(1);

    const files = readdirSync(new URL('../supabase/migrations/', import.meta.url)).filter((f) => /^\d{14}_.+\.sql$/.test(f)).length;
    const applied = Number((await t.query('SELECT count(*) AS n FROM app_meta.schema_migrations').catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n);
    add(applied === files, `migrations in the backup: ${applied} of ${files}`);
    const noRls = (await t.query("SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind = 'r' AND NOT c.relrowsecurity")).rows;
    add(noRls.length === 0, `RLS on every table${noRls.length ? `: missing on ${noRls.map((x) => x.relname).join(', ')}` : ''}`);
    const audit = (await t.query('SELECT public.verify_audit_chain() AS v')).rows[0].v;
    add(audit?.ok !== false, `audit chains intact (${JSON.stringify(audit).slice(0, 120)})`);
    const definer = Number((await t.query("SELECT count(*) AS n FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner WHERE r.rolname = 'app_definer'")).rows[0].n);
    add(definer > 0, `${definer} functions still owned by app_definer (tenant isolation inside workflow functions)`);
    const sellers = Number((await t.query('SELECT count(*) AS n FROM public.sellers')).rows[0].n);
    add(sellers > 0, `${sellers} stores restored`);

    if (source) {
      const s = new pg.Client({ connectionString: source });
      await s.connect();
      try {
        await s.query('BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY');
        const diffs = countDiffs(await rowCounts(s), await rowCounts(t));
        await s.query('COMMIT');
        // with a dump taken now, every count matches; an older dump differs where the app wrote since
        add(diffs.length === 0 || !process.argv.includes('--dump-now'),
          diffs.length ? `row counts differ from the source in ${diffs.length} tables: ${diffs.slice(0, 5).map((d) => `${d.table} ${d.source}→${d.restored}`).join(', ')}` : 'row counts equal the source in every table');
      } finally { await s.end(); }
    }
  } finally {
    await t.end();
    rmSync(tmp, { recursive: true, force: true });
  }
  const failed = checks.filter((c) => !c.ok).length;
  console.log(failed ? `\n${failed} check(s) failed: this backup cannot be trusted as it is.` : '\nThe backup restores and is complete.');
  if (failed) process.exitCode = 1;
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ restore-check: ${e.message}`); process.exit(1); });
