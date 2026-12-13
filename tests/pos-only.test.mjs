import { test } from 'node:test';
import assert from 'node:assert/strict';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';

const seller = seedUuid('seller:negarin');
const member = tenant(seller);
const toggle = 'SELECT public.team_set_pos_only($1,$2)';
test('only the store owner can change register access for active staff in this store', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, member, () => expectSqlError(db, toggle, [member.sub, false], '42501'));
    await asClaims(db, ownerOf(seller), async () => {
      await expectSqlError(db, toggle, [ownerOf(seller).sub, true], 'P0002');
      await expectSqlError(db, toggle, [tenant(seedUuid('seller:arian')).sub, true], 'P0002');
      for (const enabled of [true, false]) {
        await db.query(toggle, [member.sub, enabled]);
        const { rows } = await db.query('SELECT pos_only FROM public.seller_members WHERE user_id=$1', [member.sub]);
        assert.equal(rows[0].pos_only, enabled);
      }
    });
  } finally { await db.end(); }
});
