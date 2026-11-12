// scripts/sql-functions.mjs: the current definition of every database function from the migrations — the snapshot in
// supabase/sql-functions/ in step with them, the set equal to the database's own, and a redefinition that cannot lose the
// body it replaces (its Down is the body as it was).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { argTypes, currentFunctions, findFunction, redefine, snapshotDiff, statements, upOf } from '../scripts/sql-functions.mjs';
import { client } from './helpers.mjs';

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the snapshot is in step with the migrations (after a migration: npm run fn:snapshot)', () => {
  assert.deepEqual(snapshotDiff(), []);
});

// an extension's own functions (pg_stat_statements, installed by the host or an operator) are not the migrations' to define
test('the parsed functions are exactly the database\'s, signature by signature', async () => {
  const fns = currentFunctions();
  const rows = (await db.query(`SELECT n.nspname || '.' || p.proname AS name, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname IN ('public', 'app') AND p.prokind = 'f'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')`)).rows;
  const inDb = new Set(rows.map((r) => `${r.name}(${argTypes(r.args).join(',')})`));
  assert.deepEqual([...fns.keys()].filter((k) => !inDb.has(k)), [], 'in the migrations, not in the database');
  assert.deepEqual([...inDb].filter((k) => !fns.has(k)), [], 'in the database, not in the migrations');
});

test('the parser: bodies and DO blocks are skipped, drops by signature, renames and schema moves follow', () => {
  const sql = `
CREATE FUNCTION app.a(p_x integer DEFAULT 1, OUT r text) RETURNS text LANGUAGE sql AS $$ SELECT 'CREATE FUNCTION app.fake() AS $x$ $x$;' $$;
DO $d$ BEGIN EXECUTE 'DROP FUNCTION app.a(integer)'; END $d$;
-- DROP FUNCTION app.a(integer);
CREATE OR REPLACE FUNCTION public.b(p_t timestamptz) RETURNS void LANGUAGE plpgsql AS $function$ BEGIN END $function$;
CREATE FUNCTION public.b(p_u uuid) RETURNS void LANGUAGE sql AS $function$ SELECT 1 $function$;
DROP FUNCTION IF EXISTS public.b(timestamp with time zone);
ALTER FUNCTION public.b(uuid) RENAME TO c;
ALTER FUNCTION public.c(uuid) SET SCHEMA app;
`;
  assert.deepEqual(statements(sql).map((x) => [x.kind, x.name, x.types?.join(',') ?? null]), [
    ['create', 'app.a', 'integer'], ['create', 'public.b', 'timestamp with time zone'], ['create', 'public.b', 'uuid'],
    ['drop', 'public.b', 'timestamp with time zone'], ['rename', 'public.b', 'uuid'], ['rename', 'public.c', 'uuid']]);
  const dir = mkdtempSync(path.join(tmpdir(), 'fn-'));
  try {
    writeFileSync(path.join(dir, '20261005000001_x.sql'), `-- +migrate Up\n${sql}\n-- +migrate Down\nCREATE FUNCTION app.down_only() RETURNS void LANGUAGE sql AS $$ $$;\n`);
    const fns = currentFunctions(dir);
    assert.deepEqual([...fns.keys()].sort(), ['app.a(integer)', 'app.c(uuid)']);
    assert.match(fns.get('app.c(uuid)').sql, /^CREATE OR REPLACE FUNCTION app\.c\(p_u uuid\)/);
    // a redefinition: Up = the current body, Down = the same body, next number
    const file = redefine('app.a', 'change_a', dir);
    assert.equal(path.basename(file), '20261005000002_change_a.sql');
    const text = readFileSync(file, 'utf8');
    const up = upOf(text), down = text.split('-- +migrate Down')[1];
    assert.ok(up.includes(fns.get('app.a(integer)').sql) && down.includes(fns.get('app.a(integer)').sql));
    assert.equal(findFunction('app.a', currentFunctions(dir)).file, '20261005000002_change_a.sql');
  } finally { rmSync(dir, { recursive: true }); }
});
