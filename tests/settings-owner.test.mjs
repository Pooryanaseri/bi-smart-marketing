// Migration 0168: the store's analysis settings are written by the owner only; every member still reads them.
// Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
// the store has its settings row (as on any store whose owner set anything), inside the rolled-back transaction
const hasRow = async () => {
  await db.query('RESET ROLE');
  await db.query('INSERT INTO public.analytics_settings (seller_id) VALUES ($1) ON CONFLICT (seller_id) DO NOTHING', [A]);
  await db.query('SET LOCAL ROLE authenticated');
};
after(() => db.end());

test('a staff member reads the settings but cannot change, add or delete them', async () => {
  await asClaims(db, tenant(A), async () => {
    await hasRow();
    const row = (await db.query('SELECT r_churned_days, payment_fee_pct FROM public.analytics_settings')).rows;
    assert.equal(row.length, 1);
    assert.equal((await db.query('UPDATE public.analytics_settings SET r_churned_days = 999, payment_fee_pct = 15')).rowCount, 0);
    assert.equal((await db.query('DELETE FROM public.analytics_settings')).rowCount, 0);
    await expectSqlError(db, 'INSERT INTO public.analytics_settings (seller_id) VALUES ($1) ON CONFLICT (seller_id) DO UPDATE SET f_high = 9', [A], '42501');
    assert.deepEqual((await db.query('SELECT r_churned_days, payment_fee_pct FROM public.analytics_settings')).rows, row);
  });
});

test('the owner changes them (audited)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await hasRow();
    assert.equal((await db.query('UPDATE public.analytics_settings SET payment_fee_pct = 3 RETURNING 1')).rowCount, 1);
    const audit = await db.query(`SELECT actor_role FROM public.audit_log WHERE entity = 'analytics_settings' AND created_at = now()`);
    assert.ok(audit.rows.some((r) => r.actor_role === 'owner'), JSON.stringify(audit.rows));
  });
});
