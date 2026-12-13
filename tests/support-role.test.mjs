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
      assert.equal((await db.query('UPDATE public.analytics_settings SET owner_minutes_per_day = 10')).rowCount, 0, 'RLS keeps owner settings unchanged even with data entry');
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

// ---- 0184 and support review: owner can disable operational entry at any tier
const asSuperRole = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const tryWrite = async (sql, params) => {
  await db.query('SAVEPOINT w');
  try { await db.query(sql, params); await db.query('RELEASE SAVEPOINT w'); return 'ok'; } catch (e) { await db.query('ROLLBACK TO SAVEPOINT w'); return e.code; }
};

test('0184: a supporter without the owner\'s permission writes nothing, by any path; reading pages still keep their caches', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000186', 'support') AS u")).u;
    await db.query('SELECT public.team_set_support_data($1,false)',[user]);
    const sup = { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.support_may_enter_data() AS s')).s, false);
      assert.equal(await tryWrite("INSERT INTO public.customers (seller_id, code) VALUES ($1, 'SUP-1')", [A]), '42501');      // directly
      assert.equal(await tryWrite("UPDATE public.customers SET city = 'x' WHERE code = 'NG-C001'"), '42501');
      assert.equal(await tryWrite("SELECT public.record_call((SELECT id FROM public.customers WHERE code = 'NG-C001'), 'no_answer', NULL, $1)", [randomUUID()]), '42501');  // a function as app_definer
      assert.ok((await q1('SELECT public.goal_plan($1::date, $2::jsonb) AS r', [SEED_ANCHOR, JSON.stringify([{ horizon: 1, start: SEED_ANCHOR, end: SEED_ANCHOR }])])).r);  // its cache is kept
    });
  });
});

test('0184: the owner controls entry independently of subscription tier', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000187', 'support') AS u")).u;
    const sup = { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
    // a store the operator runs (no subscription): allowed with the owner's permission
    await db.query('SELECT public.team_set_support_data($1, true)', [user]);
    const access = (await q1('SELECT public.team_support_access() AS a')).a;
    assert.deepEqual([access.data_allowed, access.members[user]], [true, true]);
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.support_may_enter_data() AS s')).s, true);
      assert.equal(await tryWrite("INSERT INTO public.customers (seller_id, code) VALUES ($1, 'SUP-2')", [A]), 'ok');
      // decisions stay the owner's
      await expectSqlError(db, 'SELECT public.set_profit_goal(3, $1::date, ($1::date + 90), $1::date, 50000000)', [SEED_ANCHOR], '42501');
    });
    // base keeps the same permission until the owner revokes it
    await asSuperRole(() => db.query(`INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES ($1, 'base', now() + interval '10 days')
      ON CONFLICT (seller_id) DO UPDATE SET plan_key = 'base'`, [A]));
    await as(sup, async () => {
      assert.equal(await tryWrite("INSERT INTO public.customers (seller_id, code) VALUES ($1, 'SUP-3')", [A]), 'ok');
    });
    await db.query('SELECT public.team_set_support_data($1, false)', [user]);
    await as(sup,async()=>assert.equal((await q1('SELECT app.support_may_enter_data() s')).s,false));
    assert.equal((await q1('SELECT public.team_support_access() AS a')).a.data_allowed, true);
    // on «همراه»: allowed again once the owner says so
    await asSuperRole(() => db.query("UPDATE public.subscriptions SET plan_key = 'support' WHERE seller_id = $1", [A]));
    await db.query('SELECT public.team_set_support_data($1, true)', [user]);
    await as(sup, async () => {
      assert.equal(await tryWrite("INSERT INTO public.customers (seller_id, code) VALUES ($1, 'SUP-4')", [A]), 'ok');
      await expectSqlError(db, 'SELECT public.team_set_support_data($1, true)', [user], '42501');   // the supporter cannot give it
    });
    // the owner, staff and the worker are never held by the guard
    assert.equal(await tryWrite("INSERT INTO public.customers (seller_id, code) VALUES ($1, 'OWN-1')", [A]), 'ok');
    assert.equal(Number((await asSuperRole(() => q1("SELECT count(*) AS n FROM public.audit_log WHERE action = 'team.support_data_on' AND entity_id = $1", [user]))).n), 2);
  });
});

test('0184: every table of a store carries the supporter guard (a new table must add it)', async () => {
  const missing = (await db.query(`SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND c.relkind = 'r'
        AND EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'seller_id' AND NOT a.attisdropped)
        AND NOT EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid WHERE t.tgrelid = c.oid AND p.proname = 'guard_support_write')
      ORDER BY 1`)).rows.map((r) => r.relname);
  assert.deepEqual(missing, []);
});

// ---- 0186: on «همراه» the supporter prepares, the owner decides ---------------------------------------------------------
test('0186: a supporter with the owner\'s permission prepares products; prices, stock and decisions stay the owner\'s', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000188', 'support') AS u")).u;
    await db.query('SELECT public.team_set_support_data($1,false)',[user]);
    const sup = { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
    const p = await q1("SELECT id, name, sale_price::bigint AS s, cost_price::bigint AS c FROM public.products WHERE seller_id = $1 AND is_active ORDER BY sku LIMIT 1", [A]);
    // without the permission: refused
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.can_prepare() AS c')).c, false);
      await expectSqlError(db, 'SELECT public.product_save(NULL, $1::jsonb)', [JSON.stringify({ name: 'کالای پشتیبان', sale_price: 100000, cost_price: 60000 })], '42501');
    });
    await db.query('SELECT public.team_set_support_data($1, true)', [user]);
    await as(sup, async () => {
      assert.equal((await q1('SELECT app.can_prepare() AS c')).c, true);
      const id = (await q1('SELECT public.product_save(NULL, $1::jsonb) AS id', [JSON.stringify({ name: 'کالای پشتیبان', sale_price: 100000, cost_price: 60000 })])).id;
      assert.ok(id, 'a new product');
      // the same price, another detail: allowed (a product in stock keeps its purchase price in the books, for everyone)
      await db.query('SELECT public.product_save($1, $2::jsonb)', [p.id, JSON.stringify({ name: p.name, sale_price: p.s, cost_price: p.c, reorder_point: 7 })]);
      assert.equal((await q1('SELECT reorder_point FROM public.products WHERE id = $1', [p.id])).reorder_point, 7);
      // another sale price, or opening stock: the owner's
      await expectSqlError(db, 'SELECT public.product_save($1, $2::jsonb)', [p.id, JSON.stringify({ name: p.name, sale_price: p.s + 5000, cost_price: p.c })], '42501');
      await expectSqlError(db, 'SELECT public.product_save(NULL, $1::jsonb)', [JSON.stringify({ name: 'کالای با موجودی', sale_price: 100000, cost_price: 60000, stock: 5 })], '42501');
      // decisions
      await expectSqlError(db, 'SELECT public.set_profit_goal(3, $1::date, ($1::date + 90), $1::date, 50000000)', [SEED_ANCHOR], '42501');
      await expectSqlError(db, "SELECT public.team_set_support_data($1, true)", [user], '42501');
    });
  });
});

// ---- 0188: the tax page opens to the supporter ----------------------------------------------------------------------
test('0188: the supporter reads the tax lines and the store\'s tax details; changing the details stays the owner\'s; staff do not', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("SELECT public.set_tax_profile($1)", [JSON.stringify({ economic_code: '411111111111', national_id: '10101010101', memory_id: 'A1B2C3', vat_rate: 10 })]);
    const lines = (await db.query("SELECT count(*)::int AS n FROM public.tax_invoice_lines($1::date - 30, $1::date)", [SEED_ANCHOR])).rows[0].n;
    const user = (await q1("SELECT public.team_invite('09120000189', 'support') AS u")).u;
    await as({ sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' }, async () => {
      assert.equal((await db.query("SELECT count(*)::int AS n FROM public.tax_invoice_lines($1::date - 30, $1::date)", [SEED_ANCHOR])).rows[0].n, lines);
      assert.equal((await q1('SELECT memory_id FROM public.seller_tax_profiles')).memory_id, 'A1B2C3');
      await expectSqlError(db, "SELECT public.set_tax_profile($1)", [JSON.stringify({ economic_code: '1', national_id: '1', memory_id: 'ZZZZZZ', vat_rate: 9 })], '42501');
    });
    const staff = (await q1("SELECT public.team_invite('09120000180', 'staff') AS u")).u;
    await as({ sub: staff, role: 'authenticated', seller_id: A, seller_role: 'staff' }, async () => {
      await expectSqlError(db, "SELECT * FROM public.tax_invoice_lines($1::date - 30, $1::date)", [SEED_ANCHOR], '42501');
      assert.equal((await db.query('SELECT * FROM public.seller_tax_profiles')).rows.length, 0);
    });
  });
});

// ---- security review of the supporter (negative tests): nothing beyond the store and the role the database grants ----
test('a supporter cannot reach another store by claiming its id, nor become owner by claiming the role', async () => {
  const B = seedUuid('seller:arian');
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000177', 'support') AS u")).u;
    await db.query('SELECT public.team_set_support_data($1, true)', [user]);
    // claiming another store: no membership there, so no store at all
    await as({ sub: user, role: 'authenticated', seller_id: B, seller_role: 'support' }, async () => {
      assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null);
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0);
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.invoices')).n, 0);
      await expectSqlError(db, 'SELECT public.profit_leaks($1::date)', [SEED_ANCHOR], '42501');
      await expectSqlError(db, 'SELECT public.support_tasks($1::date)', [SEED_ANCHOR], '42501');
      await expectSqlError(db, "SELECT public.support_task_done('tools_review', $1::date, 5, NULL)", [SEED_ANCHOR], '42501');
      assert.equal((await q1('SELECT count(*)::int AS n FROM public.support_task_log')).n, 0);
    });
    // claiming the owner's role in the token: the database takes the role from the membership
    await as({ sub: user, role: 'authenticated', seller_id: A, seller_role: 'owner' }, async () => {
      assert.equal((await q1('SELECT app.current_seller_role() AS r')).r, 'support');
      await expectSqlError(db, "SELECT public.billing_start('base', 3, 'sandbox', $1)", [randomUUID()], '42501');
      await expectSqlError(db, 'SELECT public.team_members()', [], '42501');
      await expectSqlError(db, "SELECT public.team_set_support_data($1, true)", [user], '42501');
      await expectSqlError(db, 'SELECT public.set_profit_goal(3, $1::date, ($1::date + 90), $1::date, 50000000)', [SEED_ANCHOR], '42501');
      await expectSqlError(db, 'SELECT public.goal_guarantee_settle($1::date)', [SEED_ANCHOR], '42501');
    });
  });
});

test('a supervising supporter cannot import, nor write through any staff function; the guard holds for every one', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000176', 'support') AS u")).u;
    await db.query('SELECT public.team_set_support_data($1,false)',[user]);
    await as({ sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' }, async () => {
      assert.equal((await q1('SELECT app.can_prepare() AS c')).c, false);
      const cust = (await q1("SELECT id FROM public.customers WHERE code = 'NG-C001'")).id;
      for (const [sql, params] of [
        ['SELECT public.product_save(NULL, $1::jsonb)', [JSON.stringify({ name: 'کالای ناظر', sale_price: 1000, cost_price: 500 })]],
        ["SELECT public.record_call($1, 'no_answer', NULL, $2)", [cust, randomUUID()]],
        ["SELECT public.loyalty_redeem($1, 1, $2)", [cust, randomUUID()]],
        ["SELECT public.wallet_debit($1, 1000, 'x', NULL, $2)", [cust, randomUUID()]],
        ["UPDATE public.customers SET city = 'x' WHERE id = $1", [cust]],
        ["DELETE FROM public.customers WHERE id = $1", [cust]],
      ]) {
        await db.query('SAVEPOINT g');
        let code = null;
        try { await db.query(sql, params); } catch (e) { code = e.code; }
        await db.query('ROLLBACK TO SAVEPOINT g');
        assert.equal(code, '42501', `${sql}: refused for lack of permission`);
      }
    });
  });
});
