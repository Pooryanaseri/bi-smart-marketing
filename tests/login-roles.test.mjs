// Migration 0015: least-privilege login roles for the app and the jobs (review M-05).
// Connects with RUNTIME_DATABASE_URL / JOBS_DATABASE_URL exactly as production does.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import pg from 'pg';
import { seedUuid } from '../scripts/seed.mjs';
import { client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let runtime;
let jobs;
let admin;

before(async () => {
  for (const v of ['RUNTIME_DATABASE_URL', 'JOBS_DATABASE_URL']) {
    if (!process.env[v]) throw new Error(`${v} is not set — run npm run db:login-roles and see .env.example`);
  }
  runtime = new pg.Client({ connectionString: process.env.RUNTIME_DATABASE_URL });
  jobs = new pg.Client({ connectionString: process.env.JOBS_DATABASE_URL });
  admin = client();
  await Promise.all([runtime.connect(), jobs.connect(), admin.connect()]);
});
after(() => Promise.all([runtime.end(), jobs.end(), admin.end()]));

const q1 = async (db, sql, params) => (await db.query(sql, params)).rows[0];
const inTx = async (db, fn) => {
  await db.query('BEGIN');
  try {
    return await fn();
  } finally {
    await db.query('ROLLBACK');
  }
};

test('both logins are unprivileged and own nothing', async () => {
  for (const [db, name] of [[runtime, 'app_runtime'], [jobs, 'app_jobs']]) {
    const r = await q1(db, `SELECT current_user AS u, rolsuper, rolbypassrls, rolcreaterole, rolcreatedb, rolinherit
                              FROM pg_roles WHERE rolname = current_user`);
    assert.deepEqual(r, { u: name, rolsuper: false, rolbypassrls: false, rolcreaterole: false, rolcreatedb: false, rolinherit: false });
    const owned = await q1(admin, `SELECT count(*)::int AS n FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner WHERE r.rolname = $1`, [name]);
    assert.equal(owned.n, 0);
  }
});

test('on its own, the runtime login cannot read or write any table', async () => {
  for (const t of ['customers', 'invoices', 'sellers', 'seller_members', 'audit_log', 'campaign_logs']) {
    await inTx(runtime, () => expectSqlError(runtime, `SELECT 1 FROM public.${t} LIMIT 1`, [], '42501'));
  }
  await inTx(runtime, () => expectSqlError(runtime, "UPDATE public.customers SET city = 'x'", [], '42501'));
});

test('the runtime login reaches tenant data only through authenticated + RLS', async () => {
  await inTx(runtime, async () => {
    await runtime.query('SET LOCAL ROLE authenticated');
    await runtime.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const r = await q1(runtime, 'SELECT count(*)::int AS n, bool_and(seller_id = $1) AS only_a FROM public.customers', [A]);
    assert.ok(r.n > 0);
    assert.equal(r.only_a, true);
    assert.equal((await q1(runtime, 'SELECT count(*)::int AS n FROM public.customers WHERE seller_id = $1', [B])).n, 0);
  });
  await inTx(runtime, async () => {
    await runtime.query('SET LOCAL ROLE app_public_actions');
    await expectSqlError(runtime, 'SELECT 1 FROM public.customers LIMIT 1', [], '42501');
  });
});

test('the runtime login cannot become a privileged role', async () => {
  const adminUser = (await q1(admin, 'SELECT current_user AS u')).u;
  // 'postgres' does not exist on every cluster (CI's superuser is 'ci'); adminUser always does
  const candidates = ['app_definer', 'app_worker', 'supabase_auth_admin', 'service_role', 'postgres', adminUser, 'app_jobs'];
  const existing = (await admin.query('SELECT rolname FROM pg_roles WHERE rolname = ANY($1)', [candidates])).rows.map((r) => r.rolname);
  assert.ok(existing.includes(adminUser) && existing.includes('app_definer'));
  for (const role of existing) {
    await inTx(runtime, () => expectSqlError(runtime, `SET LOCAL ROLE "${role}"`, [], '42501'));
  }
  await inTx(runtime, () => expectSqlError(runtime, 'CREATE TABLE public.x_m05 (id int)', [], '42501'));
});

test('the jobs login can only act as app_worker', async () => {
  for (const role of ['authenticated', 'app_definer', 'app_public_actions', 'supabase_auth_admin', 'app_runtime']) {
    await inTx(jobs, () => expectSqlError(jobs, `SET LOCAL ROLE "${role}"`, [], '42501'));
  }
  await inTx(jobs, () => expectSqlError(jobs, 'SELECT 1 FROM public.sellers LIMIT 1', [], '42501'));
  await inTx(jobs, async () => {
    await jobs.query('SET LOCAL ROLE app_worker');
    const sellers = (await jobs.query('SELECT id, name FROM public.job_active_sellers()')).rows;
    assert.deepEqual(sellers.map((s) => s.id).sort(), [A, B].sort());
    assert.deepEqual(Object.keys(sellers[0]).sort(), ['id', 'name']);
    await expectSqlError(jobs, 'SELECT 1 FROM public.customers LIMIT 1', [], '42501');
  });
});

test('job_active_sellers is not callable by end users', async () => {
  for (const role of ['authenticated', 'anon', 'app_public_actions']) {
    const r = await q1(admin, "SELECT has_function_privilege($1, 'public.job_active_sellers()', 'EXECUTE') AS x", [role]);
    assert.equal(r.x, false, role);
  }
});
