// Connection + seller list for background jobs (review M-05).
// Jobs log in as app_jobs, which can do nothing except SET ROLE app_worker.
import pg from 'pg';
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

/** How many stores a nightly job works on at once: JOB_CONCURRENCY (1-16, default 4), each on its own connection. */
export function jobConcurrency(env = process.env) {
  const n = Number(env.JOB_CONCURRENCY);
  return Number.isInteger(n) && n >= 1 && n <= 16 ? n : 4;
}

/**
 * fn(connection, seller) for every active seller, `concurrency` sellers at a time (scale: 400 stores one after another
 * take hours). `client` lists the sellers and works too; the others are opened here and closed at the end. Sellers
 * are independent (each in its own transaction with its own claims), so their order does not matter. An error that
 * fn lets through stops no other seller: it is thrown once all are done. Resolves to the number of sellers.
 */
export async function forEachSeller(client, fn, concurrency = jobConcurrency()) {
  const sellers = await activeSellers(client);
  const extra = [];
  let next = 0, failure = null;
  try {
    for (let k = 1; k < Math.min(concurrency, sellers.length); k++) {
      const c = new pg.Client({ connectionString: jobsDatabaseUrl() });
      await c.connect();
      extra.push(c);
    }
    await Promise.all([client, ...extra].map(async (c) => {
      for (let i = next++; i < sellers.length; i = next++) {
        try { await fn(c, sellers[i]); } catch (e) { failure ??= e; }
      }
    }));
  } finally {
    await Promise.all(extra.map((c) => c.end().catch(() => {})));
  }
  if (failure) throw failure;
  return sellers.length;
}
