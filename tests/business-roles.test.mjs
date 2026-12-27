import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { asClaims, asRole, client, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
const sql = 'select public.store_classification($1,$2) r';
async function scenario(fn) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const q = async (s, v) => (await db.query(s, v)).rows[0]?.r;
      const root = (s, v) => asRole(db, 'none', () => db.query(s, v));
      const login = (c) => q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const report = (change = null, id = a) => q(sql, [id, change]);
      const denied = (id = a, change = null) => expectSqlError(db, sql, [id, change], '42501');
      await fn({ db, q, root, login, report, denied });
    });
  } finally {
    await db.end();
  }
}
test('admin can classify without a store session, switch back to automatic and cannot overwrite concurrent changes', () =>
  scenario(async ({ db, q, root, login, report, denied }) => {
    const sub = randomUUID();
    await denied();
    await login(tenant(a));
    await denied();
    await root('insert into public.platform_operators(user_id) values($1)', [sub]);
    await login({ sub, seller_id: '', role: 'authenticated', kimia_team: true });
    const before = await report(),
      other = await report(null, b);
    assert.ok(before.orders > 0);
    assert.ok(before.editable);
    const edit = { revision: before.revision, industry: 'jewelry', mode: 'project' };
    await report(edit);
    const updated = await report();
    assert.equal(updated.trade, 'jewelry');
    assert.equal(updated.mode, 'project');
    assert.equal(updated.orders, before.orders);
    assert.deepEqual(await report(null, b), other);
    await expectSqlError(db, sql, [a, edit], '40001');
    await expectSqlError(db, sql, [a, { ...edit, revision: updated.revision, mode: 'bad' }], '22023');
    await login(ownerOf(a));
    assert.equal((await q('select app.growth_model(current_date) r')).mode, 'project');
    await login({ sub, seller_id: '', role: 'authenticated', kimia_team: true });
    await report({ ...edit, mode: '', revision: updated.revision });
    const automatic = await report();
    assert.equal(automatic.manual, null);
    assert.equal(automatic.mode, automatic.suggested);
    await login({ sub, monitor_visit: randomUUID(), role: 'authenticated' });
    await denied();
  }));
test('direct support doubles as coach, classification respects store, write consent, blocks and revocation', () =>
  scenario(async ({ q, root, login, report, denied }) => {
    const sub = randomUUID(),
      agent = { sub, seller_id: a, role: 'authenticated' };
    await root(
      "insert into public.seller_members(user_id,seller_id,role,support_data) values($1,$2,'support',false)",
      [sub, a],
    );
    assert.ok((await q("select public.growth_read('full') r")).coaches.some((c) => c.id === sub));
    await q("select public.growth_write('ask',0,$1)", [{ id: sub, text: 'سؤال برای پشتیبان' }]);
    await root('update public.seller_members set support_data=false where user_id=$1', [sub]);
    await login(agent);
    await denied(b);
    assert.ok(
      (await q("select public.growth_read('inbox') r")).some((c) => c.question === 'سؤال برای پشتیبان'),
    );
    const current = await report();
    assert.equal(current.editable, false);
    const edit = { industry: 'furniture', mode: 'once', revision: current.revision };
    await denied(a, edit);
    await root('update public.seller_members set support_data=true where user_id=$1', [sub]);
    await report(edit);
    assert.equal((await report()).mode, 'once');
    assert.equal((await q('select app.growth_model(current_date) r')).mode, 'once');
    await root("update public.seller_members set support_blocks=ARRAY['sales'] where user_id=$1", [sub]);
    await denied();
    assert.equal(await q("select public.growth_read('inbox') r"), null);
    await root("update public.seller_members set support_blocks='{}',status='revoked' where user_id=$1", [
      sub,
    ]);
    await denied();
  }));
