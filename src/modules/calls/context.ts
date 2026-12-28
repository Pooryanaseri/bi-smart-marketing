import type { PoolClient } from 'pg';
import { constraints } from '../../lib/growth-dialog.ts';

export async function todayContext(db: PoolClient, day: string) {
  const row = (
    await db.query(`select app.current_seller_id() store, case when app.claimed_membership_role()='owner' then public.growth_read('brief')->'profile' end profile,
 (select messaging_enabled from public.messaging_settings where seller_id=app.current_seller_id()) enabled,
 (select name from public.sellers where id=app.current_seller_id()) name`)
  ).rows[0];
  return {
    store: row.store as string,
    name: row.name as string,
    limits: {
      ...constraints(row.profile ?? {}, day),
      ...(process.env.MESSAGING_ENABLED !== 'true' || !row.enabled ? { noSms: true } : {}),
    },
  };
}

export function messagingAllowed(limits: ReturnType<typeof constraints>) {
  return !limits.noSms && !limits.contacts;
}
