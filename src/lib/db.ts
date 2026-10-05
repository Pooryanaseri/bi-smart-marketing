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
