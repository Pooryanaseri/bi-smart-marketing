// Migration 0096: the share of valid invoices with a known customer, by 30-day period and by who recorded them.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const rate = async () => (await q1('SELECT public.identified_customer_rate($1::date) AS r', [SEED_ANCHOR])).r;

test('the share matches a direct count of valid invoices; cancelled ones never count (GR-08)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await rate();
    const want = await q1(`SELECT count(*)::int n, count(customer_id)::int k, coalesce(sum(total_amount) FILTER (WHERE customer_id IS NULL), 0)::numeric s
      FROM public.invoices WHERE status NOT IN ('cancelled', 'fraudulent', 'invalid')
        AND purchased_at < ($1::date + 1)::timestamptz AND purchased_at >= ($1::date - 89)::timestamptz`, [SEED_ANCHOR]);
    assert.equal(r.recent.invoices, want.n);
    assert.equal(r.recent.identified, want.k);
    assert.equal(Number(r.recent.unidentified_sales), Number(want.s));
    assert.ok(r.recent.invoices > r.recent.identified, 'the seed has walk-in invoices');
    assert.equal(r.by_period.reduce((t, p) => t + p.invoices, 0) >= r.recent.invoices, true);
    assert.equal(r.by_period.at(-1).period_end, SEED_ANCHOR);
    // cancelling every unidentified invoice: 100%
    await asRole(db, 'none', () => db.query("UPDATE public.invoices SET status = 'cancelled' WHERE seller_id = $1 AND customer_id IS NULL", [A]));
    assert.equal(Number((await rate()).recent.rate), 1);
  });
});

test('who recorded it: the user of the claim, a job, or unknown for the history', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await rate();
    assert.ok(before.by_recorder.every((x) => x.kind === 'unknown'), 'history has no recorder');
    const at = `${SEED_ANCHOR}T08:00:00Z`;
    await db.query("INSERT INTO public.invoices (order_number, status, total_amount, purchased_at) VALUES ('T-OWNER-1', 'completed', 1000, $1)", [at]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-0000000005e7', role: 'authenticated', seller_id: A })]);
    await asRole(db, 'none', () => db.query("INSERT INTO public.invoices (seller_id, order_number, status, total_amount, purchased_at, recorded_by) VALUES ($1, 'T-JOB-1', 'completed', 1000, $2, '00000000-0000-0000-0000-0000000005e7')", [A, at]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const r = await rate();
    const kinds = Object.fromEntries(r.by_recorder.map((x) => [x.kind, x]));
    assert.equal(kinds.owner.invoices, 1);
    assert.equal(kinds.owner.user_id, ownerOf(A).sub);
    assert.equal(kinds.automatic.invoices, 1);
    assert.equal(r.recent.invoices, before.recent.invoices + 2);
  });
});

test('staff sees it too; another store sees only its own', async () => {
  await asClaims(db, tenant(A), async () => assert.ok((await rate()).recent.invoices > 0));
  const a = await asClaims(db, ownerOf(A), rate);
  const b = await asClaims(db, ownerOf(B), rate);
  assert.notEqual(a.recent.invoices, b.recent.invoices);
});
