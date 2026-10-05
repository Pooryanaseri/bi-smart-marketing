// Migration 0014: customer erasure = irreversible anonymisation (review F12).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const OWNER_A = seedUuid('user:negarin:owner');
const PII = ['first_name', 'last_name', 'phone', 'email', 'birth_date', 'city'];
const AS_OF = '2026-10-01';
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const erase = (id, reason = 'درخواست حذف کتبی مشتری') =>
  q1('SELECT public.erase_customer($1, $2) AS r', [id, reason]).then((x) => x.r);

// A customer of A with purchases and a queued message (seed + demo campaigns).
async function victim() {
  return q1(`SELECT cu.id, cu.code FROM public.customers cu
              WHERE cu.phone IS NOT NULL
                AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = cu.seller_id AND i.customer_id = cu.id)
                AND EXISTS (SELECT 1 FROM public.campaign_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id AND l.status = 'queued')
              ORDER BY cu.code LIMIT 1`);
}

test('only the owner may erase, and only with a reason', async () => {
  await asClaims(db, tenant(A), async () => {
    const { id } = await victim();
    await expectSqlError(db, 'SELECT public.erase_customer($1, $2)', [id, 'درخواست مشتری'], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    for (const reason of [null, '', '  ab ']) {
      await expectSqlError(db, 'SELECT public.erase_customer($1, $2)', [id, reason], '22023');
    }
  });
  for (const role of ['anon', 'app_public_actions']) {
    const r = await q1("SELECT has_function_privilege($1, 'public.erase_customer(uuid,text)', 'EXECUTE') AS x", [role]);
    assert.equal(r.x, false, role);
  }
});

test('erasure removes every identifying field but keeps invoices and analytics', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    const invoicesBefore = (await q1('SELECT count(*)::int AS n FROM public.invoices WHERE customer_id = $1', [id])).n;
    const rfmBefore = await q1('SELECT frequency, monetary::text FROM public.customer_rfm($1::date) WHERE customer_id = $2', [AS_OF, id]);

    const r = await erase(id);
    assert.equal(r.status, 'erased');

    const cu = await q1('SELECT * FROM public.customers WHERE id = $1', [id]);
    for (const col of PII) assert.equal(cu[col], null, col);
    assert.match(cu.code, /^erased-[0-9a-f]{12}$/);
    assert.deepEqual([cu.marketing_consent, cu.archived_for_marketing], [false, true]);
    assert.equal(cu.erased_by, OWNER_A);
    assert.ok(cu.erased_at);

    assert.equal((await q1('SELECT count(*)::int AS n FROM public.invoices WHERE customer_id = $1', [id])).n, invoicesBefore);
    const rfmAfter = await q1('SELECT frequency, monetary::text, full_name FROM public.customer_rfm($1::date) WHERE customer_id = $2', [AS_OF, id]);
    assert.deepEqual({ frequency: rfmAfter.frequency, monetary: rfmAfter.monetary }, rfmBefore);
    assert.equal(rfmAfter.full_name, null);
  });
});

test('pending messages are suppressed and the customer leaves every audience', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    const queued = (await q1("SELECT count(*)::int AS n FROM public.campaign_logs WHERE customer_id = $1 AND status IN ('queued','sending')", [id])).n;
    assert.ok(queued > 0);
    const r = await erase(id);
    assert.equal(r.pending_messages_suppressed, queued);
    const left = await q1(`SELECT count(*) FILTER (WHERE status IN ('queued','sending'))::int AS pending,
                                  count(*) FILTER (WHERE suppression_reason = 'erased')::int AS erased
                             FROM public.campaign_logs WHERE customer_id = $1`, [id]);
    assert.deepEqual(left, { pending: 0, erased: queued });
    // the worker's batch never sees them
    const batch = await asRole(db, 'app_worker', async () =>
      (await db.query("SELECT customer_id FROM public.claim_outbox_batch(500, now())")).rows, 'authenticated');
    assert.ok(!batch.some((m) => m.customer_id === id));
  });
});

test('the audit log records who erased, when and why — without any PII', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id, code } = await victim();
    const before = await q1('SELECT first_name, last_name, phone FROM public.customers WHERE id = $1', [id]);
    await erase(id, 'درخواست حذف کتبی مشتری');
    const e = await q1("SELECT action, actor, actor_role, before, after FROM public.audit_log WHERE entity_id = $1 AND action = 'customer.erased'", [id]);
    assert.deepEqual([e.action, e.actor, e.actor_role], ['customer.erased', OWNER_A, 'owner']);
    assert.equal(e.before, null);
    assert.equal(e.after.reason, 'درخواست حذف کتبی مشتری');
    const text = JSON.stringify(e);
    for (const v of [before.first_name, before.last_name, before.phone, code]) {
      if (v) assert.ok(!text.includes(v), `audit must not contain ${v}`);
    }
    assert.equal((await q1('SELECT public.verify_audit_chain() AS r')).r.ok, true);
  });
});

test('an erased customer can never be re-identified or re-consented', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    await erase(id);
    await expectSqlError(db, "UPDATE public.customers SET phone = '09120000000' WHERE id = $1", [id], '42501');
    await expectSqlError(db, "UPDATE public.customers SET first_name = 'نام' WHERE id = $1", [id], '42501');
    await expectSqlError(db, "UPDATE public.customers SET code = 'C-1' WHERE id = $1", [id], '42501');
    await expectSqlError(db, 'SELECT public.record_consent_opt_in($1, $2)', [id, 'فرم رضایت امضاشده'], 'P0002'); // archived: refused
    // the superuser path is blocked by the trigger too
    await asRole(db, 'none', () =>
      expectSqlError(db, 'UPDATE public.customers SET erased_at = NULL WHERE id = $1', [id], '42501'));
  });
});

test('nobody but erase_customer can set erased_at — not even by faking the flag', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    await expectSqlError(db, 'UPDATE public.customers SET erased_at = now() WHERE id = $1', [id], '42501');
    await db.query("SELECT set_config('app.erasing', 'on', true)");
    await expectSqlError(db, 'UPDATE public.customers SET erased_at = now() WHERE id = $1', [id], '42501');
    await expectSqlError(db,
      "INSERT INTO public.customers (code, first_name, erased_at) VALUES ('X-erase', 'ن', now())", [], '42501');
  });
});

test('erasing twice is a no-op; another seller\'s customer is not found', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await victim();
    const first = await erase(id);
    const second = await erase(id);
    assert.equal(second.status, 'already_erased');
    assert.equal(new Date(second.erased_at).getTime(), new Date(first.erased_at).getTime());
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.audit_log WHERE entity_id = $1 AND action = 'customer.erased'", [id])).n, 1);

    const other = await asRole(db, 'none', () => q1('SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1', [B]));
    await expectSqlError(db, 'SELECT public.erase_customer($1, $2)', [other.id, 'درخواست مشتری'], 'P0002');
  });
});
