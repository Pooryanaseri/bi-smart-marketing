import 'server-only';
import { Pool, type PoolClient } from 'pg';
import type { TenantClaims } from './auth';

declare global {
  // eslint-disable-next-line no-var
  var __biPool: Pool | undefined;
}

function pool(): Pool {
  if (!globalThis.__biPool) {
    const connectionString = process.env.DATABASE_URL;
    if (!connectionString) throw new Error('DATABASE_URL is not set');
    globalThis.__biPool = new Pool({ connectionString, max: 5 });
  }
  return globalThis.__biPool;
}

/**
 * The ONLY way runtime code may touch the database (GR-03).
 * Inside one transaction it drops to the `authenticated` role and installs the
 * verified JWT claims, so every query is filtered by RLS on seller_id — the
 * connection's own privileges are never used to read tenant data.
 */
export async function withTenant<T>(claims: TenantClaims, fn: (db: PoolClient) => Promise<T>): Promise<T> {
  const client = await pool().connect();
  try {
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE authenticated');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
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
 * Auth-server side only (dev login stand-in): run Supabase's custom access
 * token hook for a user and return the claims it produced. Executes as
 * supabase_auth_admin — the only role allowed to call the hook.
 */
export async function claimsFromAccessTokenHook(userId: string): Promise<Record<string, unknown>> {
  const client = await pool().connect();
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
  const client = await pool().connect();
  try {
    await client.query('BEGIN');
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
