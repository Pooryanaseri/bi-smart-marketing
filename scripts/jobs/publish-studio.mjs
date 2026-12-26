import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { publish } from '../../src/lib/studio-channels.mjs';

export async function processStudio(db, { id }, deliver = publish) {
  async function tx(sql, args = []) {
    await db.query('BEGIN');
    try {
      await db.query('SET LOCAL ROLE app_worker');
      await db.query("SELECT set_config('request.jwt.claims',$1,true)", [
        JSON.stringify({ role: 'authenticated', seller_id: id, sub: '00000000-0000-0000-0000-00000000a0d9' }),
      ]);
      const res = await db.query(sql, args);
      await db.query('COMMIT');
      return res.rows[0];
    } catch (error) {
      await db.query('ROLLBACK');
      throw error;
    }
  }
  const { item } = await tx('SELECT public.job_studio_take() AS item');
  if (!item || item.blocked) return;
  const result = await deliver(id, item);
  await tx('SELECT public.job_studio_done($1,$2,$3)', [item.id, result.state, result.receipt ?? null]);
}
if (
  isMain(import.meta.url) &&
  process.env.STUDIO_ENABLED === 'true' &&
  process.env.MESSAGING_ENABLED === 'true'
) {
  const db = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await db.connect();
  try {
    await forEachSeller(db, processStudio);
  } finally {
    await db.end();
  }
}
