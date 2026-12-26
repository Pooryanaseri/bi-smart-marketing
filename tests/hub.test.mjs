import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { client, asClaims, asRole, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { details } from '../src/modules/hub/data.ts';
import { money, split, match, suggestions, scripts, priorities } from '../src/modules/hub/guide.ts';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
const scenario = (name, fn) =>
  test(name, async () => {
    const db = client();
    await db.connect();
    try {
      await asClaims(db, ownerOf(a), async () => {
        const one = async (sql, args) => (await db.query(sql, args)).rows[0];
        const login = (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
        const admin = (sql, args) => asRole(db, 'none', () => db.query(sql, args));
        await fn({ db, one, login, admin });
      });
    } finally {
      await db.end();
    }
  });
test('Persian budget, stock, rounding, matching and goal priorities', () => {
  assert.equal(money('۱٬۲۳۴'), 1234);
  assert.equal(money('١٠'), 10);
  assert.equal(money('-2'), null);
  assert.deepEqual(split(100, 20, 3), { each: 26, extra: 2 });
  assert.equal(split(100, 100, 2), null);
  assert.equal(
    suggestions(
      [
        { in_stock: true, price: 5, name: 'a' },
        { in_stock: false, price: 3, name: 'b' },
      ],
      5,
      '',
    ).length,
    1,
  );
  assert.equal(match({ trade: 'a', city: 'x', wanted: 'b' }, { trade: 'b', city: 'x', wanted: 'a' }), 5);
  assert.match(priorities(2, 1, 1, 0, 0, 0), /سررسید/);
});
scenario(
  'Only assigned coach and authorized support edit acquisition templates, then revocation is immediate',
  async ({ db, one, login, admin }) => {
    const staff = tenant(a);
    await one('insert into public.hub_rules(coach) values($1)', [staff.sub]);
    await login(staff);
    for (const [kind, bodies] of Object.entries(scripts))
      for (const body of bodies) await one('select public.set_message_template($1,0,$2)', [kind, body]);
    await expectSqlError(db, "select public.set_message_template('birthday',0,null)", [], '42501');
    await expectSqlError(db, 'select public.hub_referrals(true)', [], '42501');
    await login(ownerOf(a));
    await one('update public.hub_rules set coach=null');
    await login(staff);
    await expectSqlError(db, "select public.set_message_template('referral_invite',0,null)", [], '42501');
    await admin(
      "update public.seller_members set role='support',support_data=true where seller_id=$1 and user_id=$2",
      [a, staff.sub],
    );
    await one("select public.set_message_template('referral_invite',0,null)");
    await admin('update public.seller_members set support_data=false where seller_id=$1 and user_id=$2', [
      a,
      staff.sub,
    ]);
    await expectSqlError(db, "select public.set_message_template('referral_invite',0,null)", [], '42501');
  },
);
scenario(
  'Opt-in auto referral: one batch per day, consenting repeat customer and valid friend link',
  async ({ db, one, admin }) => {
    await admin(
      'insert into public.messaging_settings(seller_id,messaging_enabled) values($1,true) on conflict(seller_id) do update set messaging_enabled=true',
      [a],
    );
    await one(
      'insert into public.referral_programs(seller_id,referee_reward,referrer_reward,min_satisfaction) values($1,1,1,0) on conflict(seller_id) do update set enabled=true,referee_reward=1,referrer_reward=1,min_satisfaction=0',
      [a],
    );
    const { id } = await one(
      "insert into public.customers(id,code,phone,consent_sms) select g,$1,'+989123123012',true from (select gen_random_uuid() g from generate_series(1,32)) t where not app.in_global_holdout(app.current_seller_id(),g) limit 1 returning id",
      [randomUUID().slice(0, 8)],
    );
    await one(
      `insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select $1,gen_random_uuid()::text,'completed',500000,500000,100000,now()-i*interval '1 day' from generate_series(2,15) i`,
      [id],
    );
    await one('insert into public.hub_rules(quota) values(1)');
    await asRole(db, 'app_worker', () => one('select public.job_growth_pulse()'));
    const n = await one(
      "select count(*)::int n from public.smart_suggestions where suggestion_type='referral_invite' and created_at>=now()",
    );
    assert.equal(n.n, 1);
    assert.equal((await one('select public.hub_referrals(true) n')).n, 0);
    assert.ok(await one("select code from public.gift_links where kind='friend'"));
  },
);
scenario(
  'Published source is bound to the storefront, inquiry is deduplicated and only first valid sale counts',
  async ({ db, one, login }) => {
    const code = (await one('select public.set_storefront(true,null) c')).c;
    const page = (
      await one(
        "insert into public.hub_pages(title,detail,tool,theme,channel) values('جشن','راهنمای خرید','gift','jade','instagram') returning id",
      )
    ).id;
    const { id } = await one('select id from public.products where is_active and sale_price>0 limit 1');
    await one("select set_config('app.hub_page',$1,true)", [page]);
    await login(ownerOf(b));
    assert.equal(await one('select id from public.hub_pages where id=$1', [page]), undefined);
    await login({});
    const submit = () =>
      asRole(db, 'app_public_actions', () =>
        one("select public.storefront_request($1,$2,'09121237912','test',true,null) r", [code, id]),
      );
    assert.equal((await submit()).r, 'sent');
    assert.equal((await submit()).r, 'sent');
    await login(ownerOf(a));
    const day = (await one("select (now() at time zone 'Asia/Tehran')::date::text d")).d;
    const data = await details(db, day, 2);
    assert.equal(data.pages[0].requests, 1);
    assert.equal(data.pages[0].buyers, 0);
    const customer = await one(
      'select i.id,i.customer_id,c.acquisition_channel from public.storefront_requests r join public.inquiries i on i.id=r.inquiry_id join public.customers c on c.id=i.customer_id where r.hub_page=$1',
      [page],
    );
    assert.equal(customer.acquisition_channel, 'instagram');
    assert.ok(data.leads.some((x) => x.id === customer.id));
    await one("insert into public.hub_contacts(inquiry_id,stage,due) values($1,'ready',current_date)", [
      customer.id,
    ]);
    await one(
      `insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select $1,gen_random_uuid()::text,'completed',500000,500000,100000,now() from generate_series(1,2)`,
      [customer.customer_id],
    );
    const after = await details(db, day, 1);
    assert.equal(after.pages[0].buyers, 1);
    assert.equal(after.pages[0].sale, 500000);
    assert.ok(!after.leads.some((x) => x.id === customer.id));
    await one('update public.hub_pages set active=false');
    await login({});
    assert.equal((await submit()).r, 'closed');
  },
);
scenario(
  'Network: explicit opt in, separate recipient approval, single partner link and withdrawal',
  async ({ db, login, one }) => {
    const list =
      "insert into public.hub_directory(label,city,trade,wanted,visible) values('فروشگاه','تهران','گل','هدیه',true)";
    await one(list);
    await login(ownerOf(b));
    await one(list);
    const deal = (
      await one('insert into public.hub_deals(partner,pct,amount) values($1,10,1) returning id', [a])
    ).id;
    const respond = async (yes) => (await one('select public.hub_decide($1,$2) r', [deal, yes])).r;
    assert.equal(await respond(true), 'stale');
    await login(ownerOf(a));
    assert.equal(await respond(true), 'active');
    assert.equal(await respond(true), 'stale');
    await login(ownerOf(b));
    assert.ok((await one('select code from public.hub_deals where id=$1', [deal])).code);
    await login(ownerOf(a));
    assert.equal(await respond(false), 'closed');
  },
);
