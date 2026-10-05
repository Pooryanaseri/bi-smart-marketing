// Connection + seller list for background jobs (review M-05).
// Jobs log in as app_jobs, which can do nothing except SET ROLE app_worker.
import { databaseUrl } from './db-guard.mjs';

/** JOBS_DATABASE_URL (login role app_jobs). Falls back to DATABASE_URL outside production only. */
export function jobsDatabaseUrl() {
  const url = process.env.JOBS_DATABASE_URL?.trim();
  if (url) return url;
  if (process.env.NODE_ENV === 'production') {
    console.error('❌ JOBS_DATABASE_URL تنظیم نشده است / JOBS_DATABASE_URL is required in production (login role app_jobs).');
    process.exit(2);
  }
  console.warn('⚠ JOBS_DATABASE_URL is not set; using DATABASE_URL (development only).');
  return databaseUrl();
}

/** Active sellers, read through public.job_active_sellers() as app_worker. */
export async function activeSellers(client) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    const { rows } = await client.query('SELECT id, name FROM public.job_active_sellers()');
    await client.query('COMMIT');
    return rows;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}
