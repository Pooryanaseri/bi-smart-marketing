#!/usr/bin/env node
// «نسخه نمایشی» as ONE SQL file to paste into Supabase → SQL Editor → Run: no Node, no command line on the
// presenter's computer, and the app's login (app_runtime) and its password are left exactly as they are.
//
//   DATABASE_URL=<a LOCAL, freshly migrated database> node scripts/build-supabase-demo.mjs [out.sql]
//   (npm run db:demo-file; default out: supabase-demo.sql, git-ignored)
//
// The file:
//   1. stops with a Persian message when the database has no structure yet (run supabase-schema.sql first),
//   2. applies the newest migrations the database lacks (the last UPDATE_COUNT; each once, recorded in
//      app_meta.schema_migrations as scripts/migrate.mjs records it, so `npm run migrate` stays in step),
//   3. makes the sample stores and their analyses: the very statements `npm run demo:setup` sends (seed + the
//      nightly jobs for the seed's date), recorded here against the local database. Sample data only (synthetic
//      Persian, scripts/seed.mjs); no secrets, no connection details. Safe to run again (upserts, idempotent jobs).
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import pg from 'pg';
import { splitMigration } from './migrate.mjs';
import { demoAnchor, demoSteps } from './lib/demo-steps.mjs';
import { databaseUrl, isLocalDatabase } from './lib/db-guard.mjs';
import { seedUuid } from './seed.mjs';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DIR = path.join(ROOT, 'supabase', 'migrations');
// written as supabase-demo-1.sql, supabase-demo-2.sql, … (see PART_BYTES)
const OUT = path.resolve(process.argv.slice(2).find((a) => !a.startsWith('--')) ?? 'supabase-demo.sql');
const UPDATE_COUNT = 12;
const q = (s) => `'${s.replace(/'/g, "''")}'`;

const url = databaseUrl();
if (!isLocalDatabase(url)) {
  console.error('❌ db:demo-file records against a LOCAL database only (it runs the seed and jobs there).');
  process.exit(2);
}

// 0. a fresh, fully migrated local database (no store yet): what is recorded is exactly a first demo:setup
const migrate = spawnSync(process.execPath, ['scripts/migrate.mjs', 'up'], { cwd: ROOT, env: process.env, encoding: 'utf8' });
if (migrate.status !== 0) { console.error(migrate.stderr || migrate.stdout); process.exit(1); }
{
  const c = new pg.Client({ connectionString: url });
  await c.connect();
  const { rows: [{ n }] } = await c.query('SELECT count(*)::int AS n FROM public.sellers');
  await c.end();
  if (n) {
    console.error(`❌ the local database already has ${n} store(s); use a fresh database (createdb, then this).`);
    process.exit(2);
  }
}

// 1. record the demo steps
const tmp = mkdtempSync(path.join(tmpdir(), 'demo-sql-'));
const rec = path.join(tmp, 'record.sql');
const anchor = demoAnchor();                                 // the sample history ends on the day the file is built
const env = {
  ...process.env, JOBS_DATABASE_URL: url, NODE_ENV: 'development', SQL_RECORD_FILE: rec, SEED_ANCHOR: anchor,
  NODE_OPTIONS: `${process.env.NODE_OPTIONS ?? ''} --import=${pathToFileURL(path.join(ROOT, 'scripts/lib/sql-recorder.mjs')).href}`.trim(),
};
for (const [name, args] of demoSteps(anchor)) {
  const r = spawnSync(process.execPath, args, { cwd: ROOT, env, encoding: 'utf8' });
  if (r.status !== 0) {
    console.error(`❌ ${name}\n${(r.stderr || r.stdout || '').trim().split('\n').slice(-6).join('\n')}`);
    process.exit(1);
  }
  console.log(`✓ ${name}`);
}
// each connection's statements together (a job may run sellers side by side), connections in order of first use
const byConn = new Map();
for (const line of readFileSync(rec, 'utf8').split('\n').filter(Boolean)) {
  const { c, sql } = JSON.parse(line);
  if (!byConn.has(c)) byConn.set(c, []);
  byConn.get(c).push(sql);
}
const statements = [...byConn.values()].flat();
rmSync(tmp, { recursive: true, force: true });

// 2. the file
const files = readdirSync(DIR).filter((f) => f.endsWith('.sql')).sort();
const migrations = files.map((f) => {
  const [, version, name] = /^(\d{14})_([a-z0-9_]+)\.sql$/.exec(f);
  const sql = readFileSync(path.join(DIR, f), 'utf8');
  return { f, version, name, sql, upSql: splitMigration(sql, f).upSql, checksum: createHash('sha256').update(sql).digest('hex') };
});
const older = migrations.slice(0, -UPDATE_COUNT), newer = migrations.slice(-UPDATE_COUNT);

// Supabase's SQL Editor takes about 1 MB per run (a longer text is cut mid-statement): parts of at most PART_BYTES,
// split only between statements; a transaction cut in two is committed and reopened with its SET LOCAL / claims.
const PART_BYTES = 700_000;
const fa = (n) => String(n).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[d]);
const header = (i, n) => `-- =============================================================================
-- کیمیا (هوش تجاری فروشگاه): فروشگاه نمونه برای نمایش — بخش ${fa(i)} از ${fa(n)}
-- Supabase → SQL Editor → New query → همه متن این فایل → Run. بخش‌ها را به ترتیب اجرا کنید.
-- Generated by scripts/build-supabase-demo.mjs (last migration: ${files.at(-1)}; sample history ends ${anchor}).
-- داده نمونه تا ${anchor} است؛ ANALYTICS_AS_OF را در Vercel نگذارید تا تاریخ اپ همان امروز باشد.
-- بخش ۱ اگر ساختار پایگاه داده نیست می‌ایستد (اول supabase-schema.sql) و تازه‌ترین تغییرهای ساختار را که پایگاه
-- داده ندارد اضافه می‌کند (هر کدام یک بار)؛ بعد فروشگاه‌های نمونه («پوشاک نگارین» و «خانه و آشپزخانه آرین») و
-- تحلیل‌هایشان. داده ساختگی، بدون هیچ رمز. کاربر اپ (app_runtime) و رمزش دست نمی‌خورد. اجرای دوباره بی‌خطر است.
-- =============================================================================
`;
let structure = `
DO $guard$
DECLARE missing text;
BEGIN
  IF to_regclass('app_meta.schema_migrations') IS NULL OR to_regclass('public.sellers') IS NULL THEN
    RAISE EXCEPTION 'ساختار پایگاه داده هنوز ساخته نشده است: اول فایل supabase-schema.sql را اجرا کنید، بعد همین فایل را.';
  END IF;
  SELECT string_agg(v, ', ') INTO missing
    FROM unnest(ARRAY[${older.map((m) => q(m.version)).join(',')}]::text[]) v
   WHERE NOT EXISTS (SELECT 1 FROM app_meta.schema_migrations s WHERE s.version = v);
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'این پایگاه داده نسخه قدیمی ساختار را دارد (نیست: %). npm run migrate را اجرا کنید یا پروژه تازه بسازید.', missing;
  END IF;
END
$guard$;
`;
for (const m of newer) {
  const tag = `m${m.version}`;
  if (m.upSql.includes(`$${tag}$`) || m.upSql.includes(`$s${m.version}$`)) throw new Error(`${m.f}: dollar-quote tag clash`);
  structure += `\n-- ----------------------------------------------------------------------------- ${m.f} (only if missing)\n`
    + `DO $${tag}$\nBEGIN\n  IF NOT EXISTS (SELECT 1 FROM app_meta.schema_migrations WHERE version = ${q(m.version)}) THEN\n`
    + `    EXECUTE $s${m.version}$\n${m.upSql}\n$s${m.version}$;\n`
    + `    INSERT INTO app_meta.schema_migrations (version, name, checksum) VALUES (${q(m.version)}, ${q(m.name)}, ${q(m.checksum)});\n`
    + `  END IF;\nEND\n$${tag}$;\n`;
}
// a later part run before part 1 stops with a message (part 1 records the newest migration and the sample stores)
const later = `DO $order$ BEGIN
  IF to_regclass('app_meta.schema_migrations') IS NULL OR to_regclass('public.sellers') IS NULL THEN
    RAISE EXCEPTION 'اول بخش ۱ را اجرا کنید (فایل supabase-demo-1.sql)، بعد بخش‌های بعدی را به ترتیب.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM app_meta.schema_migrations WHERE version = ${q(migrations.at(-1).version)})
     OR NOT EXISTS (SELECT 1 FROM public.sellers WHERE id = ${q(seedUuid('seller:negarin'))}) THEN
    RAISE EXCEPTION 'اول بخش ۱ را اجرا کنید (فایل supabase-demo-1.sql)، بعد بخش‌های بعدی را به ترتیب.';
  END IF;
END $order$;`;

const bytes = (x) => Buffer.byteLength(x);
const parts = [];
let cur = [`${structure}\n-- ----------------------------------------------------------------------------- sample stores + analyses`];
let size = bytes(cur[0]) + 2000, inTx = false, preamble = [];
for (const st of statements) {
  if (size + bytes(st) + 1 > PART_BYTES) {
    if (inTx) cur.push('COMMIT;');
    parts.push(cur);
    cur = [later, ...(inTx ? ['BEGIN;', ...preamble] : [])];
    size = cur.reduce((n, x) => n + bytes(x) + 1, 2000);
  }
  cur.push(st);
  size += bytes(st) + 1;
  if (/^BEGIN;$/i.test(st)) { inTx = true; preamble = []; }
  else if (/^(COMMIT|ROLLBACK);$/i.test(st)) { inTx = false; preamble = []; }
  else if (inTx && /^(SET LOCAL |SELECT set_config\()/i.test(st)) preamble.push(st);
}
parts.push(cur);
if (inTx) throw new Error('the recording ends inside a transaction');

const base = OUT.replace(/\.sql$/, '');
parts.forEach((p, i) => {
  const n = parts.length;
  const done = i === n - 1
    ? 'فروشگاه نمونه آماده است؛ در اپ «ورود به‌عنوان مالک» را بزنید'
    : `بخش ${fa(i + 1)} از ${fa(n)} انجام شد؛ حالا فایل ${path.basename(base)}-${i + 2}.sql`;
  const text = `${header(i + 1, n)}${p.join('\n')}\n\nSELECT ${q(done)} AS "نتیجه";\n`;
  if (bytes(text) > 900_000) throw new Error(`part ${i + 1} is ${bytes(text)} bytes`);
  writeFileSync(`${base}-${i + 1}.sql`, text);
  console.log(`✓ ${base}-${i + 1}.sql: ${(bytes(text) / 1e3).toFixed(0)} KB`);
});
console.log(`  ${newer.length} newest migrations (each once) + ${statements.length} data statements, in ${parts.length} parts`);
