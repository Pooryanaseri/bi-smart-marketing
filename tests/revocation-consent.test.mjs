// Migration 0009: revocation takes effect immediately (review M-02/F11) and
// consent has an append-only, one-way history (review M-03/F12).
// Every test runs in a rolled-back transaction on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const STAFF_A = seedUuid('user:negarin:staff');
const OWNER_A = seedUuid('user:negarin:owner');
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** Change memberships/sellers as the platform first, then act as the user — same transaction. */
async function afterPlatformChange(platformSql, claims, fn, role = 'authenticated') {
  await db.query('BEGIN');
  try {
    for (const [sql, params] of platformSql) await db.query(sql, params);
    await db.query(`SET LOCAL ROLE ${role}`);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
    return await fn();
  } finally {
    await db.query('ROLLBACK');
  }
}

// ------------------------------------------------------------ revocation ----
test('a valid token of a revoked member sees and writes nothing, immediately', async () => {
  await afterPlatformChange([["UPDATE public.seller_members SET status = 'revoked' WHERE user_id = $1", [STAFF_A]]],
    tenant(A), async () => {
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0);
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.invoices')).n, 0);
      await expectSqlError(db, "INSERT INTO public.customers (code) VALUES ('REVOKED-1')", [], '42501');
    });
});

test('suspending a seller cuts off even its owner', async () => {
  await afterPlatformChange([["UPDATE public.sellers SET status = 'suspended' WHERE id = $1", [A]]],
    ownerOf(A), async () => {
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0);
      assert.equal((await q1("SELECT count(*)::int AS n FROM public.customer_rfm('2026-10-01')")).n, 0);
    });
});

test('a demoted owner loses owner powers although the token still says owner', async () => {
  await afterPlatformChange([["UPDATE public.seller_members SET role = 'staff' WHERE user_id = $1", [OWNER_A]]],
    ownerOf(A), async () => {
      assert.equal((await q1('SELECT app.current_seller_role() AS r')).r, 'staff');
      const r = await db.query('UPDATE public.messaging_settings SET bulk_audience_threshold = 900');
      assert.equal(r.rowCount, 0, 'owner-only settings are no longer writable');
      const { id } = await q1("SELECT id FROM public.campaigns WHERE seller_id = $1 LIMIT 1", [A]);
      await expectSqlError(db, 'SELECT public.decide_campaign($1, true)', [id], '42501');
      await expectSqlError(db, 'SELECT public.dispatch_campaign($1)', [id], '42501');
    });
});

test('a token naming a seller the user does not belong to grants nothing', async () => {
  // A's staff user, but the token claims seller B
  await asClaims(db, { sub: STAFF_A, role: 'authenticated', seller_id: B, seller_role: 'owner' }, async () => {
    assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null);
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0);
  });
});

test('trusted server roles still act on job claims (no user membership needed)', async () => {
  const job = { sub: '00000000-0000-0000-0000-0000000005e0', role: 'authenticated', seller_id: A };
  await asClaims(db, job, async () => {
    const rows = await db.query("SELECT * FROM public.claim_outbox_batch(1, '2026-10-01T07:00:00Z')");
    assert.ok(Array.isArray(rows.rows));
  }, 'app_worker');
  await asClaims(db, job, async () => {
    assert.ok((await q1('SELECT count(*)::int AS n FROM public.customers')).n > 0);
  }, 'app_definer');
  // …while the same job claims as an end user are worthless
  await asClaims(db, job, async () => {
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0);
  });
});

// --------------------------------------------------------------- consent ----
test('consent: staff may opt a customer out (logged), but never back in', async () => {
  await asClaims(db, tenant(A), async () => {
    const { id } = await q1('SELECT id FROM public.customers WHERE marketing_consent LIMIT 1');
    await db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [id]);
    const ev = await q1('SELECT marketing_consent, source, actor FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC, id DESC LIMIT 1', [id]);
    assert.deepEqual(ev, { marketing_consent: false, source: 'staff', actor: STAFF_A });
    await expectSqlError(db, 'UPDATE public.customers SET marketing_consent = true WHERE id = $1', [id], '42501');
  });
});

test('consent: archiving for marketing is one-way', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await q1('SELECT id FROM public.customers LIMIT 1');
    await db.query('UPDATE public.customers SET archived_for_marketing = true WHERE id = $1', [id]);
    await expectSqlError(db, 'UPDATE public.customers SET archived_for_marketing = false WHERE id = $1', [id], '42501');
  });
});

test('consent: re-granting needs the owner and written evidence, and is recorded', async () => {
  await asClaims(db, tenant(A), async () => {
    const { id } = await q1('SELECT id FROM public.customers WHERE NOT marketing_consent AND NOT archived_for_marketing LIMIT 1');
    await expectSqlError(db, "SELECT public.record_consent_opt_in($1, 'فرم امضاشده ۱۲۳')", [id], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await q1('SELECT id FROM public.customers WHERE NOT marketing_consent AND NOT archived_for_marketing LIMIT 1');
    await expectSqlError(db, "SELECT public.record_consent_opt_in($1, 'ok')", [id], '22023');
    await db.query("SELECT public.record_consent_opt_in($1, 'فرم رضایت امضاشده شماره ۱۲۳ — ۱۴۰۵/۰۷/۱۳')", [id]);
    assert.equal((await q1('SELECT marketing_consent FROM public.customers WHERE id = $1', [id])).marketing_consent, true);
    const ev = await q1('SELECT source, evidence, actor FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC, id DESC LIMIT 1', [id]);
    assert.equal(ev.source, 'owner_evidence');
    assert.match(ev.evidence, /فرم رضایت/);
    assert.equal(ev.actor, OWNER_A);
    // the evidence path does not leak into later plain updates of the same transaction
    await db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [id]);
    await expectSqlError(db, 'UPDATE public.customers SET marketing_consent = true WHERE id = $1', [id], '42501');
    await expectSqlError(db, "SELECT public.record_consent_opt_in(gen_random_uuid(), 'فرم رضایت امضاشده')", [], 'P0002');
  });
});

test('consent history is append-only and tenant-scoped', async () => {
  await asClaims(db, ownerOf(A), async () => {
    assert.deepEqual((await db.query('SELECT DISTINCT seller_id FROM public.consent_events')).rows.map((r) => r.seller_id), [A]);
    await expectSqlError(db, 'DELETE FROM public.consent_events', [], '42501');
    await expectSqlError(db, "UPDATE public.consent_events SET source = 'staff'", [], '42501');
    const { customer_id } = await q1('SELECT customer_id FROM public.consent_events LIMIT 1');
    await expectSqlError(db,
      "INSERT INTO public.consent_events (seller_id, customer_id, marketing_consent, archived, source) VALUES ($1, $2, true, false, 'staff')",
      [A, customer_id], '42501');
  });
});

test('the unsubscribe link is recorded as the customer\'s own opt-out', async () => {
  await db.query('BEGIN');
  try {
    const { id: logId, customer_id } = await q1(`SELECT l.id, l.customer_id FROM public.campaign_logs l
      JOIN public.customers c ON c.id = l.customer_id WHERE c.consent_sms AND c.consent_email LIMIT 1`);
    await asRole(db, 'app_public_actions', () => db.query('SELECT public.opt_out_by_log($1)', [logId]), 'none');
    const ev = await q1('SELECT consent_sms, consent_email, source, evidence FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC, id DESC LIMIT 1', [customer_id]);
    assert.deepEqual([ev.consent_sms, ev.consent_email], [false, true]);   // an SMS link: SMS only
    assert.equal(ev.source, 'opt_out_link');
    assert.match(ev.evidence, new RegExp(logId));
  } finally {
    await db.query('ROLLBACK');
  }
});
