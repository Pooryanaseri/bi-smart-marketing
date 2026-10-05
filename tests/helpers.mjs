import pg from 'pg';

export function client(url = process.env.DATABASE_URL) {
  if (!url) throw new Error('DATABASE_URL is not set — run with .env.local (see README)');
  return new pg.Client({ connectionString: url });
}

/**
 * Run fn as the `authenticated` API role with the given JWT claims, exactly as
 * the runtime does (src/lib/db.ts). Always rolled back: tests never persist.
 */
export async function asClaims(db, claims, fn, role = 'authenticated') {
  await db.query('BEGIN');
  try {
    await db.query(`SET LOCAL ROLE ${role}`);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
    return await fn();
  } finally {
    await db.query('ROLLBACK');
  }
}

export const tenant = (sellerId) => ({ sub: '00000000-0000-4000-8000-000000000001', role: 'authenticated', seller_id: sellerId });

export const TENANT_TABLES = [
  'product_categories', 'products', 'customers', 'invoices', 'invoice_items', 'inventory_events', 'analytics_settings',
  'job_runs', 'product_affinity_rules',
  'events_calendar', 'messaging_settings', 'campaigns', 'campaign_assignments', 'campaign_logs', 'action_outcome_logs',
];

/** Run fn as another role inside the current transaction, then switch back. */
export async function asRole(db, role, fn, back = 'authenticated') {
  await db.query(`SET LOCAL ROLE ${role}`);
  try {
    return await fn();
  } finally {
    await db.query(`SET LOCAL ROLE ${back}`);
  }
}

/** Expect a query to fail with a given SQLSTATE inside a savepoint. */
export async function expectSqlError(db, sql, params, code) {
  await db.query('SAVEPOINT expect_err');
  try {
    await db.query(sql, params);
  } catch (e) {
    await db.query('ROLLBACK TO SAVEPOINT expect_err');
    if (code && e.code !== code) throw new Error(`expected SQLSTATE ${code}, got ${e.code}: ${e.message}`);
    return e;
  }
  throw new Error(`expected an error from: ${sql}`);
}
