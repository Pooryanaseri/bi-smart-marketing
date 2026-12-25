import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';

export async function scanSeller(db, { id }) {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE app_worker');
    await db.query("SELECT set_config('request.jwt.claims',$1,true)", [
      JSON.stringify({
        role: 'authenticated',
        seller_id: id,
        sub: '00000000-0000-0000-0000-00000000a0d9',
      }),
    ]);
    const { rows } = await db.query('SELECT public.job_growth_pulse() AS n');
    await db.query('COMMIT');
    return rows[0].n;
  } catch (error) {
    await db.query('ROLLBACK');
    throw error;
  }
}
if (isMain(import.meta.url)) {
  const db = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await db.connect();
  try {
    console.log('growth-pulse stores:', await forEachSeller(db, scanSeller));
  } finally {
    await db.end();
  }
}
