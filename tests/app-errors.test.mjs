// Migration 0195: server errors in one place — masked (no number, email, phone or id), grouped by fingerprint per
// hour, written only by the app's public actions role, read by the health-check job and the operator only.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { errorRecord, errorsAlertLine, maskMessage } from '../src/lib/app-errors.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the message is masked; the route is the pattern; the fingerprint is stable', () => {
  assert.equal(maskMessage(`duplicate key ${randomUUID()} for ali@example.ir 09121234567 order 12345\nstack line`),
    'duplicate key <id> for <email> <phone> order #');
  const a = errorRecord(new Error('boom 4242'), { method: 'GET', path: '/customers/abc' }, { routeType: 'render', routePath: '/customers/[id]' });
  const b = errorRecord(new Error('boom 9999'), { method: 'GET', path: '/customers/xyz' }, { routeType: 'render', routePath: '/customers/[id]' });
  assert.deepEqual([a.kind, a.route, a.message], ['page', '/customers/[id]', 'boom #']);
  assert.equal(a.fingerprint, b.fingerprint, 'the same error on other records is one kind');
  assert.equal(errorRecord('x', null, { routeType: 'action', routePath: '/goal' }).kind, 'action');
  assert.equal(errorsAlertLine({ errors: 0, kinds: 0 }), null);
  assert.match(errorsAlertLine({ errors: 3, kinds: 1, top: [{ route: '/goal', message: 'boom #', count: 3 }] }), /3 \(1 kinds\) — \/goal: boom # \(3\)/);
});

test('recorded by the public actions role only, grouped; read by the worker and the operator only', async () => {
  await db.query('BEGIN');
  try {
    const fp = 'f'.repeat(32);
    await asRole(db, 'app_public_actions', async () => {
      await db.query("SELECT public.record_app_error($1, 'page', '/goal', 'boom 123456 at 09121234567', 'd1')", [fp]);
      await db.query("SELECT public.record_app_error($1, 'page', '/goal', 'boom 123456 at 09121234567', NULL)", [fp]);
    }, 'none');
    const row = (await db.query('SELECT count, message, digest FROM public.app_errors WHERE fingerprint = $1', [fp])).rows[0];
    assert.deepEqual([row.count, row.message, row.digest], [2, 'boom # at #', 'd1'], 'grouped; digits masked in the database too');
    const r = await asRole(db, 'app_worker', async () => (await db.query('SELECT public.app_errors_recent(60) AS r')).rows[0].r, 'none');
    assert.ok(Number(r.errors) >= 2);
    await asRole(db, 'authenticated', async () => {
      await expectSqlError(db, "SELECT public.record_app_error($1, 'page', '/x', 'y', NULL)", ['a'.repeat(32)], '42501');
      await expectSqlError(db, 'SELECT * FROM public.app_errors', [], '42501');
      await expectSqlError(db, 'SELECT public.app_errors_recent(60)', [], '42501');
    }, 'none');
  } finally { await db.query('ROLLBACK'); }
  const A = seedUuid('seller:negarin');
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.operator_app_errors(24)', [], '42501');
    await asRole(db, 'none', () => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    assert.ok(Array.isArray((await db.query('SELECT public.operator_app_errors(24) AS e')).rows[0].e));
  });
});
