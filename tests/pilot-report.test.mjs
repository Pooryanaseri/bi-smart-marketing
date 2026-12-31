// The pilot report (scripts/pilot-report.mjs): what blocks a store, in plain Persian, from counts only.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { markdown, pilotVerdict, readPilotStores, storeFrom } from '../scripts/pilot-report.mjs';

const base = { name: 'فروشگاه', weeks: 3, sub: 'trial', products: 20, costMissing: 0, customers: 50, consenting: 20, invoices30: 45, identifiedPct: 70,
  daysSinceSale: 1, proposed: 6, decided: 4, done: 3, measured: 1, assessedCampaigns: 2, positiveCampaigns: 1, daysSinceUse: 2 };

test('a store that meets the bar has no ✗; each shortfall says what to do', () => {
  assert.ok(pilotVerdict(base).every((v) => v.ok !== false));
  const weak = pilotVerdict({ ...base, invoices30: 12, identifiedPct: 20, costMissing: 4, decided: 0, measured: 0, daysSinceUse: 15 });
  const bad = weak.filter((v) => v.ok === false);
  assert.equal(bad.length, 5);
  assert.ok(bad.every((v) => v.todo));
  assert.match(bad[0].text, /۱۲ فاکتور/);
  // no findings yet with little data is expected, not a failure
  assert.equal(pilotVerdict({ ...base, proposed: 0, decided: 0 }).find((v) => /پیشنهادی ساخته نشده/.test(v.text)).ok, null);

});

test('rows become numbers; the Markdown names each store and its week', () => {
  const s = storeFrom({ name: 'الف', created_at: new Date(Date.now() - 15 * 86_400_000), sub: 'trial', products: '3', cost_missing: '1', customers: '9',
    consenting: '2', n30: '10', id30: '4', last_sale: null, proposed: '0', decided: '0', done: '0', measured: '0', assessed: '2', positive: '1', last_use: null });
  assert.deepEqual([s.weeks, s.identifiedPct, s.daysSinceSale, s.daysSinceUse], [2, 40, null, null]);
  assert.deepEqual([s.assessedCampaigns, s.positiveCampaigns], [2, 1]);
  const md = markdown([s], new Date('2026-10-24'));
  assert.match(md, /## الف/);
  assert.match(md, /هفته ۳ از ۸/);
  assert.match(md, /دوره رایگان/);
});

test('the pilot value criterion uses controlled campaign outcomes independently of insight estimates', () => {
  const criterion = (changes) => pilotVerdict({ ...base, ...changes }).find((v) => v.text.includes('گروه کنترل'));
  assert.equal(criterion({ assessedCampaigns: 0, positiveCampaigns: 0, measured: 3 }).ok, null);
  assert.equal(criterion({ positiveCampaigns: 0, measured: 3 }).ok, false);
  assert.equal(criterion({ measured: 0 }).ok, true);
  assert.match(criterion({}).text, /از ۲.*۱ کمپین/);
});

test('the pilot report counts only completed evaluated campaigns in the correct store', { skip: !process.env.DATABASE_URL }, async () => {
  const { client } = await import('./helpers.mjs');
  const db = client();
  await db.connect();
  try {
    await db.query('BEGIN');
    const sellers = (await db.query("SELECT id, name FROM public.sellers WHERE status = 'active' ORDER BY id LIMIT 2")).rows;
    assert.equal(sellers.length, 2);
    const counts = async () => {
      const stores = await readPilotStores(db);
      return sellers.map(({ name }) => {
        const store = stores.find((s) => s.name === name);
        return [store.assessedCampaigns, store.positiveCampaigns];
      });
    };
    const before = await counts();
    for (const [outcome, complete] of [['positive', true], ['not_positive', true], ['positive', false], ['insufficient_sample', true]]) {
      await db.query(`INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, evidence)
        VALUES ($1, gen_random_uuid(), 'campaign', $2, $3)`, [sellers[0].id, outcome,
        JSON.stringify({ window: { complete }, outcome_rule: 'controlled', delta_net_profit_95: [1, 5] })]);
    }
    assert.deepEqual(await counts(), [[before[0][0] + 2, before[0][1] + 1], before[1]]);
  } finally {
    await db.query('ROLLBACK');
    await db.end();
  }
});
test('low frequency stores use commitments instead of supermarket quotas',()=>{
 for(const mode of ['project','rare','once','cold']){
   const s={...base,mode,invoices30:4,identifiedPct:20,decided:1,leads:3,converted:1};
   assert.equal(pilotVerdict(s).some(x=>x.ok===false),false);
   assert.ok(pilotVerdict({...s,overdue:1}).some(x=>x.ok===false));
 }
});
test('deployment gate rejects changed, extra, missing or empty migrations',async()=>{
 const {sameLedger}=await import('../scripts/pilot-check.mjs');
 const row={name:'store',version:'1',checksum:'v1'};
 assert.ok(sameLedger([row],[row]));
 for(const stale of [[],[row,row],[{...row,checksum:'old'}]]) assert.equal(sameLedger([row],stale),false);
 assert.equal(sameLedger([],[]),false);
});

test('only the two audited legacy releases with the exact reconciliation migration pass preflight',async()=>{
  const {sameLedger}=await import('../scripts/pilot-check.mjs');
  const {loadMigrations}=await import('../scripts/migrate.mjs');
  const local=await loadMigrations();
  const historical=local.map(x=>({...x}));
  const coach=historical.find(x=>x.version==='20261229000001');
  coach.checksum='25d28cbda423e3e5c6b79500db59363540f61e2da0300f3331e2a569459f9142';
  historical.find(x=>x.version==='20261231000001').checksum='507bddaa0b0b146fd14d7463380ce961336b3e8ab104c471badbc1d010157dd4';
  assert.ok(sameLedger(local,historical));
  const before=x=>x.version<'20261231000005';
  assert.equal(sameLedger(local.filter(before),historical.filter(before)),false);
  assert.equal(sameLedger(local,historical.filter(before)),false);
  coach.checksum='unknown';
  assert.equal(sameLedger(local,historical),false);
});
