// Historical payment regressions exercise the previous grants ONLY inside a rollback.
// No role or permission changes persist and the current ACL is tested separately.
import { readFileSync } from 'node:fs';
const prior = readFileSync(new URL('../supabase/migrations/20261224000002_retire_checkout.sql',import.meta.url),'utf8').split('-- +migrate Down')[1];

export async function legacyBillingTransaction(db, fn) {
  await db.query('BEGIN');
  try {
    await db.query(prior);
    return await fn();
  } finally { await db.query('ROLLBACK'); }
}

export function asLegacyMember(db,claims,fn) {
  return legacyBillingTransaction(db,async()=>{
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)",[JSON.stringify(claims)]);
    return fn();
  });
}
