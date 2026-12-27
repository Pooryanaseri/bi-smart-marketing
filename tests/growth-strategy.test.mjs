import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
async function session(run) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const set = (c) => db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const one = async (sql, p = []) => Object.values((await db.query(sql, p)).rows[0])[0];
      const date = await one('select (now() at time zone app.business_tz())::date::text');
      await run(db, set, one, date);
    });
  } finally {
    await db.end();
  }
}
test('owner pins one live period and stale forms cannot replace it', () =>
  session(async (db, set, one, date) => {
    const sql = 'select public.choose_coaching_goal($1,$2,$2,$3)';
    for (const h of [3, 12])
      await db.query(
        'insert into public.revenue_goals(horizon_months,month_start,month_end,target) values ($1,$2,$2::date+($1*29),100000) on conflict do nothing',
        [h, date],
      );
    await db.query(sql, [3, date, 0]);
    const choice = await one('select public.coaching_goal()');
    assert.equal(choice.horizon, 3);
    await db.query(
      'update public.revenue_goals set updated_at=clock_timestamp(),target=200000 where horizon_months=12',
    );
    assert.deepEqual(await one('select public.coaching_goal()'), choice);
    await expectSqlError(db, sql, [12, date, 0], 'P0001');
    await db.query(sql, [12, date, choice.version]);
    assert.equal((await one('select public.coaching_goal()')).horizon, 12);
    await set(tenant(a));
    await expectSqlError(db, sql, [3, date, choice.version], '42501');
    await set(ownerOf(b));
    assert.equal(await one('select public.coaching_goal()'), null);
  }));
test('consented follow-up, separate later case for skill review, managerial policy and revocation', () =>
  session(async (db, set, one, date) => {
    const admin = randomUUID(),
      agent = randomUUID(),
      lead = randomUUID(),
      other = randomUUID();
    const team = (sub) => ({ sub, role: 'authenticated', kimia_team: true });
    const support = { sub: agent, seller_id: a, role: 'authenticated' };
    await asRole(db, 'none', async () => {
      await db.query('insert into public.platform_operators(user_id) values($1)', [admin]);
      for (const id of [lead, other]) {
        await db.query(
          "insert into app.kimia_team(user_id,label,email,kind,created_by) values($1,'سرپرست',$2,'lead',$3)",
          [id, id + '@test.invalid', admin],
        );
        await db.query('insert into app.support_leads(user_id,appointed_by) values($1,$2)', [id, admin]);
      }
      await db.query(
        "insert into app.kimia_team(user_id,label,email,kind,created_by,supervisor_id) values($1,'پشتیبان',$2,'agent',$3,$4)",
        [agent, agent + '@test.invalid', admin, lead],
      );
      await db.query('insert into app.kimia_assignments(person,store) values($1,$2)', [agent, a]);
      await db.query(
        "insert into public.seller_members(seller_id,user_id,role,status) values($1,$2,'support','active')",
        [a, agent],
      );
    });
    const read = (m) => one('select public.coach_cases($1)', [m]);
    const sql = 'select public.coach_case_change($1,$2,$3,$4,$5)';
    const write = (op, rev, data) => db.query('select public.growth_write($1,$2,$3)', [op, rev, data]);
    await set(team(admin));
    assert.ok((await one('select public.growth_team()')).includes(agent));
    async function create() {
      await set(ownerOf(a));
      const rev = (await one("select public.growth_read('brief')")).revision;
      await write('start', rev, { action: 'تماس با مشتری', target: 1, due: date, focus: 'orders' });
      await write('ask', 0, { id: agent, text: 'پرسش خصوصی' });
      const id = (await one("select public.growth_read('full')")).requests.find(
        (r) => !r.reply && !r.revoked,
      ).id;
      await set(support);
      await write('reply', 0, { id, text: 'پاسخ نمونه' });
      assert.ok(!(await read('agent')).some((x) => x.id === id));
      await set(ownerOf(a));
      await db.query(sql, ['link', id, null, null, rev + 1]);
      await set(support);
      assert.ok(!JSON.stringify(await read('agent')).includes('خصوصی'));
      await db.query(sql, ['touch', id, null, null, null]);
      await set(ownerOf(a));
      await write('check', rev + 1, { done: 1 });
      await write('review', rev + 2, {
        decision: 'adapt',
        lesson: 'تمرین امروز',
        actualMinutes: 4,
        extraCost: 10,
        components: [
          { data: { cash: 10, minutes: 4 }, checked: 10, randomized: true, complete: true, net: -150 },
        ],
      });
      return id;
    }
    const id = await create();
    await set(team(other));
    assert.deepEqual(await read('team'), []);
    await expectSqlError(db, sql, ['train', id, 'verify', null, null], '42501');
    await set(team(lead));
    const row = (await read('team'))[0];
    assert.equal(row.complete, true);
    assert.equal(row.net, null);
    await db.query(sql, ['train', id, 'verify', null, null]);
    await expectSqlError(db, sql, ['assess', id, 'pass', id, null], '42501');
    await expectSqlError(db, sql, ['decide', id, 'stop', null, null], '42501');
    const later = await create();
    await set(team(lead));
    await db.query(sql, ['assess', id, 'pass', later, null]);
    await set(team(admin));
    assert.equal((await read('team'))[0].net, -150);
    await db.query(sql, ['decide', id, 'stop', null, null]);
    await expectSqlError(db, sql, ['revisit', id, 'repeat', null, null], '42501');
    await asRole(db, 'none', async () => {
      await db.query('update app.growth_links set reconsider=current_date-1 where request=$1', [id]);
    });
    await expectSqlError(db, sql, ['revisit', id, 'repeat', later, null], '42501');
    await asRole(db, 'none', async () => {
      await db.query("update app.growth_links set decided=linked-interval '1 day' where request=$1", [id]);
    });
    await expectSqlError(db, sql, ['revisit', id, 'repeat', later, null], '42501'); // negative profit
    await asRole(db, 'none', async () => {
      await db.query('update app.growth_links set pilot_net=120 where request=$1', [later]);
    });
    assert.deepEqual((await read('team')).find((x) => x.id === id).eligible, [later]);
    await db.query(sql, ['revisit', id, 'repeat', later, null]);
    assert.equal((await read('team')).find((x) => x.id === id).verified, true);
    await expectSqlError(db, sql, ['revisit', id, 'adapt', null, null], '42501');
    await set(ownerOf(a));
    await write('revoke', 0, { id });
    for (const [c, m] of [
      [support, 'agent'],
      [team(lead), 'team'],
      [team(admin), 'team'],
    ]) {
      await set(c);
      assert.deepEqual(
        (await read(m)).map((x) => x.id),
        [later],
      );
    }
  }));

test('private links and goal selection have separate privilege boundaries', () =>
  session(async (db, set, one) => {
    for (const table of ['goal_choices', 'growth_links'])
      await expectSqlError(db, 'select * from app.' + table, [], '42501');
    assert.equal(
      await one("select prosecdef from pg_proc where oid='app.finish_growth_link()'::regprocedure"),
      false,
    );
    for (const signature of [
      'public.coaching_goal()',
      'public.choose_coaching_goal(integer,date,date,bigint)',
    ]) {
      assert.equal(
        await one("select proowner='app_definer'::regrole from pg_proc where oid=$1::regprocedure", [
          signature,
        ]),
        true,
      );
    }
    assert.equal(
      await one("select has_column_privilege('app_definer','public.revenue_goals','target','select')"),
      false,
    );
    assert.equal(await one("select has_table_privilege('app_definer','app.growth_links','select')"), false);
    await asRole(db, 'app_definer', async () => {
      assert.equal(await one('select count(*)::int from app.goal_choices where seller=$1', [b]), 0);
      await expectSqlError(
        db,
        'insert into app.goal_choices(seller,actor,horizon,starts,ends) values($1,$2,3,current_date,current_date+89)',
        [b, ownerOf(a).sub],
        '42501',
      );
    });
  }));
