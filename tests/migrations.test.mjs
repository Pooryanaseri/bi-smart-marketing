import {reversibleFixture} from './support/migration-boundary.mjs';
// GR-10: every migration must apply, fully revert, and re-apply cleanly.
// Runs only against TEST_MIGRATIONS_DATABASE_URL (a disposable local database).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { client } from './helpers.mjs';

const url = process.env.TEST_MIGRATIONS_DATABASE_URL;

function migrate(...args) {
  const r = spawnSync(process.execPath, ['scripts/migrate.mjs', ...args], {
    env: { ...process.env, MIGRATE_DATABASE_URL: url },
    encoding: 'utf8',
  });
  assert.equal(r.status, 0, `migrate ${args.join(' ')} failed:\n${r.stdout}\n${r.stderr}`);
}

async function publicObjects() {
  const db = client(url);
  await db.connect();
  try {
    const { rows: [r] } = await db.query(`
      SELECT (SELECT count(*) FROM pg_tables WHERE schemaname = 'public')::int AS tables,
             (SELECT count(*) FROM pg_views WHERE schemaname = 'public')::int AS views,
             (SELECT count(*) FROM pg_policies WHERE schemaname = 'public')::int AS policies,
             (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
               WHERE n.nspname IN ('public', 'app')
                 AND NOT EXISTS (SELECT 1 FROM pg_depend d
                                 WHERE d.objid = p.oid AND d.deptype = 'e'))::int AS functions,
             (SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND NOT rowsecurity)::int AS no_rls`);
    return r;
  } finally {
    await db.end();
  }
}

test('reversible prefix round-trip and protected migration boundaries', { skip: !url && 'TEST_MIGRATIONS_DATABASE_URL not set' }, async () => {
  migrate('shim');
  migrate('down', '--all', '--allow-data-loss');
  assert.deepEqual(await publicObjects(), { tables: 0, views: 0, policies: 0, functions: 0, no_rls: 0 });

  await reversibleFixture(url);
  const up1 = await publicObjects();
  assert.ok(up1.tables >= 8 && up1.policies >= 25, JSON.stringify(up1));
  assert.equal(up1.no_rls, 0);

  migrate('down', '--all', '--allow-data-loss');
  assert.deepEqual(await publicObjects(), { tables: 0, views: 0, policies: 0, functions: 0, no_rls: 0 });

  await reversibleFixture(url);
  assert.deepEqual(await publicObjects(), up1);
  migrate('down', '--all', '--allow-data-loss');
});
