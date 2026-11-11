// Migration 0183: «پشتیبان», the app's supporter as a store member — added and removed by the owner; staff rights plus
// reading the owner's analysis (goal plan with the leaks tool, purchase prices, profit leaks, system status, the team's
// shares); refused every decision, setting, the books, the audit log, billing and the team. Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { accessTokenFor } from '../src/lib/local-auth.mjs';
import { verifyAccessToken } from '../src/lib/session-tokens.mjs';
import { asClaims, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const as = async (claims, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
  try { return await fn(); } finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
};

test('the owner adds a supporter; the supporter reads the owner\'s analysis and decides nothing; removal ends it at once', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000183', 'support') AS u")).u;
    const sup = { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
    const team = (await db.query('SELECT role FROM public.team_members() WHERE user_id = $1', [user])).rows;
    assert.deepEqual(team.map((r) => r.role), ['support']);

    const ownerView = {
      leaks: (await q1('SELECT public.profit_leaks($1::date) AS r', [SEED_ANCHOR])).r,
      lever: (await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g.levers.find((l) => l.key === 'leaks'),
      costs: (await db.query('SELECT sku, cost_price FROM public.product_list() ORDER BY sku LIMIT 5')).rows,
      board: (await db.query('SELECT count(*)::int AS n FROM public.team_scoreboard($1::date - 29, $1::date)', [SEED_ANCHOR])).rows[0].n,
    };
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.current_seller_role() AS r')).r, 'support');
      assert.equal((await q1('SELECT app.sees_owner_views() AS s')).s, true);
      // reads like the owner
      // the same leaks, except old credit (from the books, the owner's): marked, not hidden as «nothing»
      const leaks = (await q1('SELECT public.profit_leaks($1::date) AS r', [SEED_ANCHOR])).r;
      const sans = (r) => r.leaks.filter((l) => l.key !== 'credit');
      assert.deepEqual(sans(leaks), sans(ownerView.leaks));
      assert.equal(leaks.leaks.find((l) => l.key === 'credit').owner_only, true);
      assert.deepEqual((await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g.levers.find((l) => l.key === 'leaks'), ownerView.lever);
      assert.deepEqual((await db.query('SELECT sku, cost_price FROM public.product_list() ORDER BY sku LIMIT 5')).rows, ownerView.costs);
      assert.equal((await db.query('SELECT count(*)::int AS n FROM public.team_scoreboard($1::date - 29, $1::date)', [SEED_ANCHOR])).rows[0].n, ownerView.board);
      assert.ok((await q1('SELECT public.system_status() AS s')).s);
      // decides nothing
      await expectSqlError(db, "SELECT public.team_invite('09120000184', 'staff')", [], '42501');
      await expectSqlError(db, 'SELECT public.team_members()', [], '42501');
      await expectSqlError(db, 'SELECT public.set_profit_goal(3, $1::date, ($1::date + 90), $1::date, 50000000)', [SEED_ANCHOR], '42501');
      await expectSqlError(db, "SELECT public.billing_start('base', 3, 'sandbox', $1)", [randomUUID()], '42501');
      const upd = await db.query('UPDATE public.analytics_settings SET owner_minutes_per_day = 10');
      assert.equal(upd.rowCount, 0, 'settings are the owner\'s');
      // the books and the audit log stay the owner's
      for (const t of ['acc_entries', 'audit_log', 'billing_payments']) {
        await db.query('SAVEPOINT r');
        try {
          assert.equal((await q1(`SELECT count(*)::int AS n FROM public.${t}`)).n, 0, `${t}: nothing visible`);
          await db.query('RELEASE SAVEPOINT r');
        } catch (e) {
          await db.query('ROLLBACK TO SAVEPOINT r');
          if (e.code !== '42501') throw e;                               // or refused outright
        }
      }
    });
    // the owner removes the supporter: no store from that moment
    await db.query("SELECT public.team_set_status($1, 'revoked')", [user]);
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null);
      await expectSqlError(db, 'SELECT public.profit_leaks($1::date)', [SEED_ANCHOR], '42501');
    });
  });
});

test('a staff member still does not read the owner\'s analysis', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000185', 'staff') AS u")).u;
    await as({ sub: user, role: 'authenticated', seller_id: A, seller_role: 'staff' }, async () => {
      assert.equal((await q1('SELECT app.sees_owner_views() AS s')).s, false);
      await expectSqlError(db, 'SELECT public.profit_leaks($1::date)', [SEED_ANCHOR], '42501');
      const c = (await db.query('SELECT cost_price FROM public.product_list() LIMIT 3')).rows;
      assert.ok(c.every((r) => r.cost_price == null), 'no purchase prices for staff');
    });
  });
});

test('a supporter\'s session token carries the role; an unknown role is refused', () => {
  const env = { JWT_SECRET: 'x'.repeat(40) };
  const t = accessTokenFor(randomUUID(), { seller_id: A, seller_role: 'support' }, env);
  const c = verifyAccessToken(t, { jwtSecret: env.JWT_SECRET });
  assert.equal(c?.seller_role, 'support');
  const bad = accessTokenFor(randomUUID(), { seller_id: A, seller_role: 'admin' }, env);
  assert.equal(verifyAccessToken(bad, { jwtSecret: env.JWT_SECRET })?.seller_role, undefined);
});
