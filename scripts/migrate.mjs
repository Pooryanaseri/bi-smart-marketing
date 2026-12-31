#!/usr/bin/env node
// Reversible migration runner for supabase/migrations/*.sql.
//
// Each file holds two sections:
//   -- +migrate Up
//   ...
//   -- +migrate Down
//   ...
// Usage:
//   node scripts/migrate.mjs up                 apply all pending migrations
//   node scripts/migrate.mjs down [--steps=N]   revert the last N (default 1)
//   node scripts/migrate.mjs down --all         revert everything
//   ... down --allow-data-loss                  let a Down that guards live data proceed
//   node scripts/migrate.mjs status             list applied / pending
//   node scripts/migrate.mjs shim               apply supabase/local/auth-shim.sql (local only)
// Every migration runs in its own transaction. Applied versions are tracked in
// app_meta.schema_migrations (outside `public`, so it is not an API table).
import { readFileSync } from 'node:fs';
import { readdir, readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { assertLocalOrOverride, databaseUrl } from './lib/db-guard.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const MIGRATIONS_DIR = path.join(ROOT, 'supabase', 'migrations');
const SHIM = path.join(ROOT, 'supabase', 'local', 'auth-shim.sql');
const FILE_RE = /^(\d{14})_([a-z0-9_]+)\.sql$/;

export function splitMigration(sql, file) {
  const up = sql.search(/^--\s*\+migrate\s+Up\s*$/im);
  const down = sql.search(/^--\s*\+migrate\s+Down\s*$/im);
  if (up === -1 || down === -1 || down < up) {
    throw new Error(`${file}: needs "-- +migrate Up" followed by "-- +migrate Down"`);
  }
  const upSql = sql.slice(up, down).replace(/^.*\n/, '').trim();
  const downSql = sql.slice(down).replace(/^.*\n/, '').trim();
  if (!upSql || !downSql) throw new Error(`${file}: Up and Down sections must both be non-empty`);
  return { upSql, downSql };
}

export async function loadMigrations() {
  const files = (await readdir(MIGRATIONS_DIR)).filter((f) => f.endsWith('.sql')).sort();
  const out = [];
  for (const file of files) {
    const m = FILE_RE.exec(file);
    if (!m) throw new Error(`bad migration filename: ${file} (expected <14-digit timestamp>_<name>.sql)`);
    const sql = await readFile(path.join(MIGRATIONS_DIR, file), 'utf8');
    out.push({
      version: m[1],
      name: m[2],
      file,
      checksum: createHash('sha256').update(sql).digest('hex'),
      ...splitMigration(sql, file),
    });
  }
  return out;
}

// Verified historical releases 0d29428 and cf91e90. Never change stored checksums.
// The named forward migration restores both review functions and the renewal guard.
const previousReleases = new Map([
  ['20261229000001', ['coach_reviews','25d28cbda423e3e5c6b79500db59363540f61e2da0300f3331e2a569459f9142',
    '162274791bc6f88cd2ba0a08342124af2b4eb05ddb2e217cce6a27ce50a259ee']],
  ['20261231000001', ['audit','507bddaa0b0b146fd14d7463380ce961336b3e8ab104c471badbc1d010157dd4',
    '17cce03f66b7d2d0d184f19ddeb2d201de7548bd6330addbc01f26c80bbcb420']],
]);
export function compatibleMigration(expected, recorded, release) {
  if (!expected || !recorded || expected.version !== recorded.version || expected.name !== recorded.name) return false;
  if (expected.checksum === recorded.checksum) return true;
  const pair=previousReleases.get(expected.version);
  return !!pair && expected.name===pair[0] && recorded.checksum===pair[1] && expected.checksum===pair[2]
    && release.some(m=>m.version==='20261231000005' && m.name==='review_reconciliation'
      && m.checksum==='7cf93c9fe71f61e20ba2b34cdb1ed18df55811b09aba2b94106719df96ea9692');
}

export async function ensureLedger(client) {
  await client.query(`
    CREATE SCHEMA IF NOT EXISTS app_meta;
    REVOKE ALL ON SCHEMA app_meta FROM PUBLIC;
    CREATE TABLE IF NOT EXISTS app_meta.schema_migrations (
      version    text PRIMARY KEY,
      name       text NOT NULL,
      checksum   text NOT NULL,
      applied_at timestamptz NOT NULL DEFAULT now()
    );`);
}

export async function applied(client) {
  const r = await client.query('SELECT version, name, checksum FROM app_meta.schema_migrations ORDER BY version');
  return r.rows;
}

export async function inTx(client, fn) {
  await client.query('BEGIN');
  try {
    await fn();
    await client.query('COMMIT');
  } catch (e) {
    await client.query('ROLLBACK');
    throw e;
  }
}

async function main() {
  const [cmd = 'status', ...rest] = process.argv.slice(2);
  const url = databaseUrl(process.env.MIGRATE_DATABASE_URL ? 'MIGRATE_DATABASE_URL' : 'DATABASE_URL');
  if (cmd === 'down' || cmd === 'shim') {
    assertLocalOrOverride(url, { action: `migrate ${cmd}`, overrideFlag: '--allow-nonlocal' });
  }
  const client = new pg.Client({ connectionString: url });
  await client.connect();
  try {
    if (cmd === 'shim') {
      await inTx(client, () => client.query(readFileSync(SHIM, 'utf8')));
      console.log('✓ local auth shim applied (auth.jwt, auth.uid, roles anon/authenticated/service_role)');
      return;
    }
    await ensureLedger(client);
    const all = await loadMigrations();
    const done = await applied(client);
    const doneSet = new Map(done.map((r) => [r.version, r]));

    for (const m of all) {
      const d = doneSet.get(m.version);
      if (d && d.checksum !== m.checksum && compatibleMigration(m,d,all)) {
        const ready=compatibleMigration(all.find(x=>x.version==='20261231000005'),doneSet.get('20261231000005'),all);
        console.log(m.file + (ready ? ': historical release reconciled by 20261231000005' : ': historical release needs 20261231000005'));
      } else if (d && d.checksum !== m.checksum) {
        console.warn(`⚠ ${m.file}: changed after it was applied (checksum mismatch)`);
      }
    }

    if (cmd === 'status') {
      for (const m of all) console.log(`${doneSet.has(m.version) ? '[x]' : '[ ]'} ${m.file}`);
      return;
    }

    if (cmd === 'up') {
      const pending = all.filter((m) => !doneSet.has(m.version));
      if (pending.length === 0) console.log('✓ nothing to apply');
      for (const m of pending) {
        await inTx(client, async () => {
          await client.query(m.upSql);
          await client.query(
            'INSERT INTO app_meta.schema_migrations (version, name, checksum) VALUES ($1, $2, $3)',
            [m.version, m.name, m.checksum]
          );
        });
        console.log(`↑ applied ${m.file}`);
      }
      return;
    }

    if (cmd === 'down') {
      const stepsArg = rest.find((a) => a.startsWith('--steps='));
      const steps = rest.includes('--all') ? Infinity : stepsArg ? Number(stepsArg.split('=')[1]) : 1;
      if (!(steps === Infinity || (Number.isInteger(steps) && steps > 0))) throw new Error('invalid --steps');
      const byVersion = new Map(all.map((m) => [m.version, m]));
      const toRevert = done.slice().reverse().slice(0, steps);
      if (toRevert.length === 0) console.log('✓ nothing to revert');
      for (const d of toRevert) {
        const m = byVersion.get(d.version);
        if (!m) throw new Error(`applied migration ${d.version}_${d.name} has no file; cannot revert`);
        await inTx(client, async () => {
          if (rest.includes('--allow-data-loss')) await client.query("SET LOCAL migrate.allow_data_loss = 'on'");
          await client.query(m.downSql);
          await client.query('DELETE FROM app_meta.schema_migrations WHERE version = $1', [m.version]);
        });
        console.log(`↓ reverted ${m.file}`);
      }
      return;
    }

    throw new Error(`unknown command: ${cmd} (up | down | status | shim)`);
  } finally {
    await client.end();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ migrate: ${e.message}`);
    process.exit(1);
  });
}
