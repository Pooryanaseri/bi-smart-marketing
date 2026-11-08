// Migration 0169: public.basket_pairs_summary returns exactly what /basket computed from basket_rule_significance (the
// 15 strongest unordered pairs, the significant count, the first row's evidence). Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant } from './helpers.mjs';

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const OLD = `
    WITH r AS MATERIALIZED (SELECT * FROM public.basket_rule_significance($1::date) WITH ORDINALITY),
    one AS (SELECT DISTINCT ON (least(r.antecedent_product_id, r.consequent_product_id), greatest(r.antecedent_product_id, r.consequent_product_id)) r.*
              FROM r WHERE r.pair_count >= 2
             ORDER BY least(r.antecedent_product_id, r.consequent_product_id), greatest(r.antecedent_product_id, r.consequent_product_id), r.ordinality),
    top AS (SELECT * FROM one ORDER BY coalesce(one.q_value, 0), coalesce(one.lift, 0) DESC, one.ordinality LIMIT 15),
    summary AS (SELECT count(*) FILTER (WHERE r.significant) AS significant_rows, (SELECT r1.evidence FROM r r1 WHERE r1.ordinality = 1) AS first_evidence FROM r)
    SELECT s.significant_rows, s.first_evidence, t.*
      FROM summary s LEFT JOIN top t ON true
     ORDER BY coalesce(t.q_value, 0), coalesce(t.lift, 0) DESC, t.ordinality`;
const NEW = 'SELECT * FROM public.basket_pairs_summary($1::date)';
const norm = (rows) => rows.map((r) => JSON.stringify(Object.keys(r).sort().map((k) => [k, r[k]])));

for (const key of ['negarin', 'arian']) {
  test(`the same rows as the page's previous query (${key}, owner and staff, two dates)`, async () => {
    for (const claims of [ownerOf(seedUuid(`seller:${key}`)), tenant(seedUuid(`seller:${key}`))]) {
      for (const asOf of ['2026-10-01', '2026-08-15']) {
        await asClaims(db, claims, async () => {
          const a = (await db.query(OLD, [asOf])).rows;
          const b = (await db.query(NEW, [asOf])).rows;
          assert.ok(a.length >= 1);
          assert.deepEqual(norm(b), norm(a));
        });
      }
    }
  });
}
