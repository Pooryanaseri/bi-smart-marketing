// GR-03: tenant A must never read or write tenant B's rows, whatever the client sends.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, TENANT_TABLES, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

test('every tenant table: A sees exactly its own rows and none of B', async () => {
  for (const t of TENANT_TABLES) {
    const own = await db.query(`SELECT count(*)::int AS n FROM public.${t} WHERE seller_id = $1`, [A]);
    // as the owner: some tables (the ledger) are owner-only, so a staff session would see fewer rows by design
    const seen = await asClaims(db, ownerOf(A), () =>
      db.query(`SELECT count(*)::int AS n, count(*) FILTER (WHERE seller_id <> $1)::int AS foreign_rows FROM public.${t}`, [A])
    );
    assert.equal(seen.rows[0].n, own.rows[0].n, `${t}: visible rows`);
    assert.equal(seen.rows[0].foreign_rows, 0, `${t}: foreign rows leaked`);
  }
});

test('sellers: a tenant can read only its own seller row', async () => {
  const r = await asClaims(db, tenant(A), () => db.query('SELECT id FROM public.sellers'));
  assert.deepEqual(r.rows.map((x) => x.id), [A]);
});

test('A cannot fetch a B invoice by id, nor see it through v_valid_invoices', async () => {
  const { rows: [bInv] } = await db.query('SELECT id FROM public.invoices WHERE seller_id = $1 LIMIT 1', [B]);
  const r = await asClaims(db, tenant(A), async () => ({
    direct: (await db.query('SELECT 1 FROM public.invoices WHERE id = $1', [bInv.id])).rowCount,
    view: (await db.query('SELECT 1 FROM public.v_valid_invoices WHERE id = $1', [bInv.id])).rowCount,
  }));
  assert.deepEqual(r, { direct: 0, view: 0 });
});

test('INSERT: a client-supplied seller_id is overridden by the JWT claim', async () => {
  const r = await asClaims(db, tenant(A), () =>
    db.query(
      "INSERT INTO public.customers (seller_id, code, first_name) VALUES ($1, 'TEST-X1', 'آزمون') RETURNING seller_id",
      [B]
    )
  );
  assert.equal(r.rows[0].seller_id, A);
});

test('UPDATE / DELETE of B rows from A affect nothing', async () => {
  const r = await asClaims(db, tenant(A), async () => ({
    upd: (await db.query("UPDATE public.customers SET city = 'هک' WHERE seller_id = $1", [B])).rowCount,
    del: (await db.query('DELETE FROM public.invoice_items WHERE seller_id = $1', [B])).rowCount,
  }));
  assert.deepEqual(r, { upd: 0, del: 0 });
});

test('seller_id is immutable: moving an own row to B is rejected', async () => {
  await asClaims(db, tenant(A), () =>
    expectSqlError(db, 'UPDATE public.customers SET seller_id = $1 WHERE seller_id = $2', [B, A], '42501')
  );
});

test('composite FK: A cannot attach its invoice to a B customer', async () => {
  const { rows: [bCust] } = await db.query('SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1', [B]);
  await asClaims(db, tenant(A), () =>
    expectSqlError(
      db,
      "INSERT INTO public.invoices (customer_id, order_number, status, purchased_at) VALUES ($1, 'TEST-FK', 'completed', now())",
      [bCust.id],
      '23503'
    )
  );
});

test('no seller_id claim => no rows and no inserts', async () => {
  const claims = { sub: '00000000-0000-4000-8000-000000000002', role: 'authenticated' };
  await asClaims(db, claims, async () => {
    for (const t of TENANT_TABLES) {
      const r = await db.query(`SELECT count(*)::int AS n FROM public.${t}`);
      assert.equal(r.rows[0].n, 0, t);
    }
    await expectSqlError(db, "INSERT INTO public.customers (seller_id, code) VALUES ($1, 'TEST-NOCLAIM')", [A], '42501');
  });
});

test('anon role has no access to tenant tables or analytics', async () => {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE anon');
    await expectSqlError(db, 'SELECT 1 FROM public.invoices', [], '42501');
    await expectSqlError(db, "SELECT 1 FROM public.inventory_intelligence('2026-10-01')", [], '42501');
  } finally {
    await db.query('ROLLBACK');
  }
});

test('analytics functions return only the caller tenant', async () => {
  const r = await asClaims(db, tenant(B), async () => ({
    inv: (await db.query("SELECT DISTINCT seller_id FROM public.inventory_intelligence('2026-10-01')")).rows,
    rfm: (await db.query("SELECT DISTINCT seller_id FROM public.customer_rfm('2026-10-01')")).rows,
    basket: (await db.query("SELECT DISTINCT seller_id FROM public.market_basket_rules('2026-10-01')")).rows,
  }));
  assert.deepEqual(r.inv.map((x) => x.seller_id), [B]);
  assert.deepEqual(r.rfm.map((x) => x.seller_id), [B]);
  assert.deepEqual(r.basket.map((x) => x.seller_id), [B]);
});
