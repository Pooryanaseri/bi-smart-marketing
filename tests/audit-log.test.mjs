// Migration 0010: append-only, tamper-evident audit log written by triggers.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const OWNER_A = seedUuid('user:negarin:owner');
const STAFF_A = seedUuid('user:negarin:staff');
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const entries = async (entityId) => (await db.query(
  'SELECT seq, action, actor, actor_role, before, after FROM public.audit_log WHERE entity_id = $1 ORDER BY seq', [entityId])).rows;

test('campaign lifecycle is audited in order, with who did what', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, incentive_type)
      VALUES ('ممیزی', 'winback', '{"segments":["At Risk"]}', 'یک هدیه کوچک کنار گذاشته‌ایم.', 'sms', 'gift') RETURNING id, created_by`)).id;
    assert.equal((await q1('SELECT created_by FROM public.campaigns WHERE id = $1', [id])).created_by, OWNER_A);
    await db.query('SELECT public.submit_campaign($1)', [id]);
    await db.query("SELECT public.decide_campaign($1, true, 'بررسی شد')", [id]);
    const log = await entries(id);
    assert.deepEqual(log.map((e) => e.action), ['campaign.created', 'campaign.status_changed', 'campaign.status_changed']);
    assert.deepEqual(log.slice(1).map((e) => [e.before.status, e.after.status]),
      [['draft', 'pending_approval'], ['pending_approval', 'approved']]);
    for (const e of log) assert.deepEqual([e.actor, e.actor_role], [OWNER_A, 'owner']);
    assert.ok(log.every((e, i) => i === 0 || BigInt(e.seq) > BigInt(log[i - 1].seq)));   // bigint arrives as a string
  });
});

test('a rejection records who rejected and why (review M-06)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, incentive_type)
      VALUES ('رد', 'winback', '{"segments":["At Risk"]}', 'یک هدیه کوچک کنار گذاشته‌ایم.', 'sms', 'gift') RETURNING id`)).id;
    await db.query('SELECT public.submit_campaign($1)', [id]);
    await db.query("SELECT public.decide_campaign($1, false, 'متن با برند هم‌خوان نیست')", [id]);
    const last = (await entries(id)).at(-1);
    assert.equal(last.after.status, 'rejected');
    assert.equal(last.after.decision_note, 'متن با برند هم‌خوان نیست');
    assert.equal(last.actor, OWNER_A);
  });
});

test('kill switch and threshold changes are audited with before/after', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('UPDATE public.messaging_settings SET messaging_enabled = false, bulk_audience_threshold = 200');
    const e = await q1("SELECT before, after, actor_role FROM public.audit_log WHERE entity = 'messaging_settings' ORDER BY seq DESC LIMIT 1");
    assert.deepEqual([e.before.messaging_enabled, e.after.messaging_enabled], [true, false]);
    assert.deepEqual([e.before.bulk_audience_threshold, e.after.bulk_audience_threshold], [100, 200]);
    assert.equal(e.actor_role, 'owner');
    // a no-op update writes nothing
    const n = (await q1('SELECT count(*)::int AS n FROM public.audit_log')).n;
    await db.query('UPDATE public.messaging_settings SET messaging_enabled = false');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.audit_log')).n, n);
  });
});

test('platform changes to memberships are audited as system, without PII', async () => {
  await db.query('BEGIN');
  try {
    await db.query("UPDATE public.seller_members SET status = 'revoked' WHERE user_id = $1", [STAFF_A]);
    const e = await q1("SELECT action, actor, actor_role, after FROM public.audit_log WHERE entity = 'membership' ORDER BY created_at DESC, seq DESC LIMIT 1");
    assert.deepEqual([e.action, e.actor, e.actor_role], ['membership.status_changed', null, 'system']);
    assert.deepEqual(Object.keys(e.after).sort(), ['is_default', 'role', 'status', 'user_id']);
  } finally {
    await db.query('ROLLBACK');
  }
});

test('only the owner reads the audit log, and only for their own seller', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("UPDATE public.messaging_settings SET daily_message_cap = 2");
    const sellers = (await db.query('SELECT DISTINCT seller_id FROM public.audit_log')).rows.map((r) => r.seller_id);
    assert.deepEqual(sellers, [A]);
  });
  await asClaims(db, tenant(A), async () => {
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.audit_log')).n, 0, 'staff sees nothing');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.audit_log WHERE seller_id = $1', [A])).n, 0);
  });
});

test('append-only: nobody can edit, delete or truncate — not even the superuser', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("UPDATE public.messaging_settings SET daily_message_cap = 2");
    await expectSqlError(db, "UPDATE public.audit_log SET actor_role = 'x'", [], '42501');
    await expectSqlError(db, 'DELETE FROM public.audit_log', [], '42501');
    await asRole(db, 'none', async () => {          // back to the connecting superuser
      await expectSqlError(db, "UPDATE public.audit_log SET actor_role = 'x'", [], '42501');
      await expectSqlError(db, 'DELETE FROM public.audit_log', [], '42501');
      await expectSqlError(db, 'TRUNCATE public.audit_log', [], '42501');
    });
  });
});

test('the hash chain verifies, and detects a tampered row', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('UPDATE public.messaging_settings SET daily_message_cap = 2');
    await db.query('UPDATE public.messaging_settings SET daily_message_cap = 3');
    const ok = (await q1('SELECT public.verify_audit_chain() AS r')).r;
    assert.equal(ok.ok, true);
    assert.ok(ok.rows >= 2);
    // A superuser bypasses the immutability trigger and rewrites history…
    const victim = await asRole(db, 'none', async () => {
      await db.query('ALTER TABLE public.audit_log DISABLE TRIGGER audit_log_no_update_delete');
      const v = await q1("SELECT seq FROM public.audit_log WHERE seller_id = $1 AND entity = 'messaging_settings' ORDER BY seq DESC LIMIT 1", [A]);
      await db.query("UPDATE public.audit_log SET after = after || '{\"daily_message_cap\": 5}' WHERE seller_id = $1 AND seq = $2", [A, v.seq]);
      return v.seq;
    });
    // …and the chain reports exactly where.
    const bad = (await q1('SELECT public.verify_audit_chain() AS r')).r;
    assert.equal(bad.ok, false);
    assert.equal(Number(bad.first_broken_seq), Number(victim));
  });
});

test('audit rows are written by triggers, so a direct insert by a tenant is impossible', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db,
      "INSERT INTO public.audit_log (seller_id, seq, action, entity, actor_role, hash) VALUES ($1, 999999, 'x.y', 'x', 'owner', 'h')",
      [A], '42501');
    await expectSqlError(db, 'SELECT app.audit_append($1, $2, $3, NULL, NULL, NULL)', [A, 'x.y', 'x'], '42501');
  });
});

// 0091: the dashboard no longer rehashes the whole chain on every view
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0d1', role: 'authenticated', seller_id: seller });
const checkpoint = async () => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.checkpoint_audit_chain() AS r')).r);
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return r;
};

test('nightly checkpoint: the view checks only newer rows, the night re-checks everything; worker only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('UPDATE public.messaging_settings SET daily_message_cap = 2');
    const cp = await checkpoint();
    assert.equal(cp.ok, true);
    const all = await asRole(db, 'none', async () => (await q1('SELECT count(*)::int n FROM public.audit_log WHERE seller_id = $1', [A])).n);
    assert.equal(cp.rows, all);
    const v1 = (await q1('SELECT public.verify_audit_chain() AS r')).r;
    assert.deepEqual([v1.ok, Number(v1.rows), v1.first_broken_seq], [true, all, null]);
    assert.ok(v1.full_check_at);
    // a newer row is chained to the checkpoint and counted
    await db.query('UPDATE public.messaging_settings SET daily_message_cap = 3');
    const v2 = (await q1('SELECT public.verify_audit_chain() AS r')).r;
    assert.deepEqual([v2.ok, Number(v2.rows)], [true, all + 1]);
    // an older row rewritten by a superuser: the view trusts the night's result until the next night finds it
    const victim = await asRole(db, 'none', async () => {
      await db.query('ALTER TABLE public.audit_log DISABLE TRIGGER audit_log_no_update_delete');
      const v = await q1('SELECT seq FROM public.audit_log WHERE seller_id = $1 AND seq <= $2 ORDER BY seq DESC LIMIT 1 OFFSET 1', [A, cp.verified_seq]);
      await db.query("UPDATE public.audit_log SET after = coalesce(after, '{}') || '{\"tampered\": true}' WHERE seller_id = $1 AND seq = $2", [A, v.seq]);
      return Number(v.seq);
    });
    assert.equal((await q1('SELECT public.verify_audit_chain() AS r')).r.ok, true);
    const night = await checkpoint();
    assert.deepEqual([night.ok, Number(night.first_broken_seq)], [false, victim]);
    const v3 = (await q1('SELECT public.verify_audit_chain() AS r')).r;
    assert.deepEqual([v3.ok, Number(v3.first_broken_seq)], [false, victim]);
  });
  // only the worker writes checkpoints; only the owner reads them, and only the own store's
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.checkpoint_audit_chain()', 'EXECUTE') AS x", [role])).x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await checkpoint();
    assert.equal((await q1('SELECT count(*)::int n FROM public.audit_chain_checkpoints')).n, 1);
    await expectSqlError(db, 'UPDATE public.audit_chain_checkpoints SET ok = true', [], '42501');
  });
  await asClaims(db, tenant(A), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.audit_chain_checkpoints')).n, 0, 'staff');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.audit_chain_checkpoints WHERE seller_id = $1', [A])).n, 0);
  });
});
