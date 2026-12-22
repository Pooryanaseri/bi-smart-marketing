import 'server-only';
import { pgConnection } from './db-errors.mjs';
import { Pool, type PoolClient } from 'pg';
import type { TenantClaims } from './auth';

declare global {
  // eslint-disable-next-line no-var
  var __biPool: Pool | undefined;
  // eslint-disable-next-line no-var
  var __biDevAdminPool: Pool | undefined;
}

/**
 * Runtime pool. Logs in as app_runtime (migration 0015, review M-05): a role
 * that can only SET ROLE to authenticated / app_public_actions. In production
 * RUNTIME_DATABASE_URL is required, and a privileged login is refused.
 */
const envMs = (name: string, dflt: number) => {
  const v = Number(process.env[name]);
  return Number.isFinite(v) && v > 0 ? v : dflt;
};

/**
 * Limits for one transaction (review of 2026-10-22): a runaway query or a transaction left open must not hold one of
 * the few connections for ever. The slowest page statement on a 300k-invoice store takes a few seconds; a file import
 * raises its own limit (importBatch). Local to the transaction, so a pooled connection carries nothing to the next user.
 */
const TX_LIMITS = `SELECT set_config('statement_timeout', $1, true), set_config('idle_in_transaction_session_timeout', $2, true)`;
const txLimits = () => [`${envMs('DB_STATEMENT_TIMEOUT_MS', 60_000)}ms`, `${envMs('DB_IDLE_IN_TX_TIMEOUT_MS', 60_000)}ms`];

function pool(): Pool {
  if (!globalThis.__biPool) {
    const prod = process.env.NODE_ENV === 'production';
    const connectionString = process.env.RUNTIME_DATABASE_URL || (prod ? undefined : process.env.DATABASE_URL);
    if (!connectionString) throw new Error(prod ? 'RUNTIME_DATABASE_URL is not set' : 'RUNTIME_DATABASE_URL / DATABASE_URL is not set');
    // A request must not wait for ever for a free connection. The per-statement limits are set inside each
    // transaction (txLimits), not at connection start: a transaction-mode pooler (PgBouncer, Supavisor port 6543),
    // which many stores on one database need, refuses or drops startup parameters.
    const p = new Pool({
      ...pgConnection(connectionString),           // DB_SSL_CA: TLS verified against the provider's authority
      max: envMs('DB_POOL_MAX', 5),
      connectionTimeoutMillis: envMs('DB_CONNECT_TIMEOUT_MS', 10_000),
      idleTimeoutMillis: 30_000,
    });
    // a connection dropped while idle in the pool (database restart, idle timeout) is logged and replaced, never a crash
    p.on('error', (e) => console.error(`database pool: idle connection lost: ${e.message}`));
    globalThis.__biPool = p;
  }
  return globalThis.__biPool;
}

class PrivilegedLoginError extends Error {}
let loginChecked: Promise<void> | undefined;
/**
 * Defence in depth, once per process: never serve requests over a privileged
 * login (superuser / BYPASSRLS / CREATEROLE). Refused in production, warned in dev.
 */
async function connect(): Promise<PoolClient> {
  const client = await pool().connect();
  loginChecked ??= client
    .query<{ privileged: boolean; name: string }>(
      'SELECT rolsuper OR rolbypassrls OR rolcreaterole AS privileged, rolname AS name FROM pg_roles WHERE rolname = current_user'
    )
    .then(({ rows }) => {
      if (!rows[0]?.privileged) return;
      const msg = `runtime database login "${rows[0].name}" is privileged; log in as app_runtime (RUNTIME_DATABASE_URL)`;
      if (process.env.NODE_ENV === 'production') throw new PrivilegedLoginError(msg);
      console.warn(`⚠ ${msg}`);
    })
    .catch((e) => {
      if (!(e instanceof PrivilegedLoginError)) loginChecked = undefined; // transient: check again next time
      throw e;
    });
  try {
    await loginChecked;
  } catch (e) {
    client.release();
    throw e;
  }
  return client;
}

/**
 * The ONLY way runtime code may touch the database (GR-03).
 * Inside one transaction it drops to the `authenticated` role and installs the
 * verified JWT claims, so every query is filtered by RLS on seller_id — the
 * connection's own privileges are never used to read tenant data.
 */
/** Liveness only (GET /api/health): one round trip, no role switch, no data. */
export async function pingDatabase(): Promise<boolean> {
  const client = await connect();
  try { await client.query('SELECT 1'); return true; } finally { client.release(); }
}

/** The built-in scheduler's heartbeat (0068): minutes since its last beat (null = never ran) and jobs failing in 24 h. */
export async function schedulerHeartbeat(): Promise<{ minutes_since: number | null; failing: string[]; stale_after?: number }> {
  const client = await connect();
  try { return (await client.query('SELECT public.scheduler_heartbeat() AS h')).rows[0].h; } finally { client.release(); }
}

export async function withTenant<T>(claims: TenantClaims, fn: (db: PoolClient) => Promise<T>): Promise<T> {
  const client = await connect();
  try {
    // Fixed SQL only. Claims remain bound in the following statement.
    await client.query('BEGIN; SET LOCAL ROLE authenticated');
    await client.query(`${TX_LIMITS}, set_config('request.jwt.claims', $3, true)`, [...txLimits(), JSON.stringify(claims)]);
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

/**
 * Supervisory read view. Only the authenticated server route calls this.
 * No modified token leaves this transaction, and no existing owner/support
 * server action receives these claims. The DB checks the visit and live role.
 */
export async function withMonitorRead<T>(claims: TenantClaims, seller: string, visit: string, fn: (db: PoolClient) => Promise<T>): Promise<T | null> {
  if (!claims.kimia_team || !claims.session_family) return null;
  const client = await connect();
  try {
    await client.query('BEGIN READ ONLY');
    await client.query('SET LOCAL ROLE authenticated');
    const context = { ...claims, seller_id: seller, seller_role: undefined, monitor_visit: visit };
    await client.query(`${TX_LIMITS}, set_config('request.jwt.claims', $3, true)`, [...txLimits(), JSON.stringify(context)]);
    const { rows } = await client.query('SELECT app.current_seller_id()::text AS seller');
    if (rows[0]?.seller !== seller) { await client.query('ROLLBACK'); return null; }
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally { client.release(); }
}

/**
 * Auth-server side only (dev login stand-in): run Supabase's custom access
 * token hook for a user and return the claims it produced. Executes as
 * supabase_auth_admin — the only role allowed to call the hook.
 */
export async function claimsFromAccessTokenHook(userId: string): Promise<Record<string, unknown>> {
  // Dev login only (the route refuses in production). The runtime login cannot
  // become supabase_auth_admin, so this uses the local admin connection.
  if (process.env.NODE_ENV === 'production') throw new Error('dev login is disabled in production');
  if (!globalThis.__biDevAdminPool) {
    if (!process.env.DATABASE_URL) throw new Error('DATABASE_URL is not set');
    globalThis.__biDevAdminPool = new Pool({ connectionString: process.env.DATABASE_URL, max: 1 });
  }
  const client = await globalThis.__biDevAdminPool.connect();
  try {
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE supabase_auth_admin');
    const event = { user_id: userId, claims: { sub: userId, role: 'authenticated' } };
    const { rows } = await client.query('SELECT public.custom_access_token_hook($1::jsonb) AS e', [JSON.stringify(event)]);
    await client.query('COMMIT');
    return rows[0].e.claims;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

/**
 * Public endpoints (unsubscribe link, provider webhook) — callers are already
 * authenticated by an HMAC token / webhook secret. Runs as app_public_actions,
 * a role that can execute exactly opt_out_by_log and record_delivery_status.
 */
export async function withPublicActions<T>(fn: (db: PoolClient) => Promise<T>): Promise<T> {
  const client = await connect();
  try {
    await client.query('BEGIN');
    await client.query(TX_LIMITS, txLimits());
    await client.query('SET LOCAL ROLE app_public_actions');
    const result = await fn(client);
    await client.query('COMMIT');
    return result;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}
