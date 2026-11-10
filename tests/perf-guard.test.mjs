// Speed guard: the functions behind the slowest pages (/kpi, /basket, /report, the goal card, the call list…) on the
// sample store, as its owner, against a budget about ten to twenty times today's median (30-70 ms on the sample data,
// docs/performance.md). It catches a gross regression (a nested loop, a scan per row, the 60 s /kpi of 0160) before
// it ships; the finer scaling is measured by hand on a large store (npm run ops:load-test). Read-only, rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const D = SEED_ANCHOR;
const prev = new Date(Date.parse(`${D}T12:00:00Z`) - 30 * 864e5).toISOString().slice(0, 10);
// function -> [sql, budget in ms]
const CASES = {
  'kpi_summary (period)': [`SELECT public.kpi_summary('${D}', 30, false)`, 600],
  'kpi_summary (period before)': [`SELECT public.kpi_summary('${prev}', 30, true)`, 400],
  goal_levers: [`SELECT public.goal_levers('${D}')`, 800],
  basket_pairs_summary: [`SELECT count(*) FROM public.basket_pairs_summary('${D}')`, 400],
  bundle_candidates: [`SELECT count(*) FROM public.bundle_candidates('${D}')`, 400],
  customer_rfm: [`SELECT count(*) FROM public.customer_rfm('${D}')`, 300],
  inventory_intelligence: [`SELECT count(*) FROM public.inventory_intelligence('${D}')`, 200],
  profit_leaks: [`SELECT public.profit_leaks('${D}')`, 200],
  sales_summary: [`SELECT public.sales_summary('${D}', 30)`, 200],
  call_list: [`SELECT count(*) FROM public.call_list('${D}', 5)`, 300],
  price_increase_suggestions: [`SELECT count(*) FROM public.price_increase_suggestions('${D}')`, 300],
  markdown_plan: [`SELECT count(*) FROM public.markdown_plan('${D}')`, 400],
};

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

async function timed(sql) {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const t = process.hrtime.bigint();
    await db.query(sql);
    return Number(process.hrtime.bigint() - t) / 1e6;
  } finally {
    await db.query('ROLLBACK');
  }
}

for (const [name, [sql, budget]] of Object.entries(CASES)) {
  test(`${name}: within ${budget} ms on the sample store`, async () => {
    await timed(sql);                                             // warm: plans and caches
    const runs = [await timed(sql), await timed(sql), await timed(sql)].sort((x, y) => x - y);
    assert.ok(runs[1] <= budget, `${name}: median ${Math.round(runs[1])} ms > ${budget} ms (runs ${runs.map(Math.round).join(', ')})`);
  });
}
