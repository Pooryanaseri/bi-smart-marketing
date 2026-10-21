import type { PoolClient } from 'pg';
import type { SystemStatus } from './status.mjs';

export { CHECKS, JOBS, jobState, overall } from './status.mjs';
export type { SystemStatus } from './status.mjs';

/** Owner only (migration 0070): the scheduler, this store's health, decisions and what the books need. */
export async function getSystemStatus(db: PoolClient): Promise<SystemStatus> {
  return (await db.query('SELECT public.system_status() AS s')).rows[0].s;
}
