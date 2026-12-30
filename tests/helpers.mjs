import pg from 'pg';
import { seedUuid } from '../scripts/seed.mjs';

export function client(url = process.env.DATABASE_URL) {
  if (!url) throw new Error('DATABASE_URL is not set — run with .env.local (see README)');
  return new pg.Client({ connectionString: url });
}

/**
 * Run fn as the `authenticated` API role with the given JWT claims, exactly as
 * the runtime does (src/lib/db.ts). Always rolled back: tests never persist.
 */
export async function asClaims(db, claims, fn, role = 'authenticated') {
  await db.query('BEGIN');
  try {
    await db.query(`SET LOCAL ROLE ${role}`);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
    return await fn();
  } finally {
    await db.query('ROLLBACK');
  }
}

// End-user sessions need a REAL active membership (migration 0009), so test
// sessions use the seeded demo users. tenant() = a staff member of the seller;
// owners come from ownerOf().
const SELLER_KEYS = ['negarin', 'arian'];
const keyOf = (sellerId) => {
  const k = SELLER_KEYS.find((x) => seedUuid(`seller:${x}`) === sellerId);
  if (!k) throw new Error(`unknown seller ${sellerId}`);
  return k;
};
export const tenant = (sellerId) => ({ sub: seedUuid(`user:${keyOf(sellerId)}:staff`), role: 'authenticated', seller_id: sellerId });
export const ownerOf = (sellerId) => ({ sub: seedUuid(`user:${keyOf(sellerId)}:owner`), role: 'authenticated', seller_id: sellerId, seller_role: 'owner' });

export const TENANT_TABLES = [
  'product_categories', 'products', 'customers', 'invoices', 'invoice_items', 'inventory_events', 'analytics_settings',
  'job_runs', 'product_affinity_rules',
  'events_calendar', 'messaging_settings', 'campaigns', 'campaign_assignments', 'campaign_logs', 'action_outcome_logs',
  'wallet_accounts', 'wallet_transactions', 'wallet_allocations', 'api_idempotency_keys',
  'loyalty_programs', 'loyalty_tiers', 'loyalty_accounts', 'loyalty_transactions', 'referral_programs', 'referral_logs',
  'ml_models', 'ml_predictions', 'ml_runs', 'uplift_scores', 'product_similarity', 'recommendation_evaluations', 'sales_forecasts', 'sales_forecast_backtests', 'bundle_offers', 'uplift_corrections', 'competitor_tracking', 'competitor_price_observations', 'competitor_connectors', 'competitor_checks', 'shop_integrations', 'shop_events', 'shop_order_versions', 'acc_settings', 'acc_counters', 'acc_accounts', 'suppliers', 'acc_entries', 'acc_lines', 'acc_purchases', 'acc_purchase_items', 'acc_cheques', 'acc_cash_closes', 'basket_snapshots', 'acquisition_spend', 'return_reasons', 'abandoned_checkouts', 'inquiries', 'audit_chain_checkpoints', 'report_snapshots', 'business_profiles', 'calibration_proposals', 'gift_links', 'gift_claims', 'receipt_requests', 'call_logs', 'till_addons', 'partner_payouts', 'preorders', 'preorder_reservations', 'guarantee_claims', 'profit_goals', 'customer_market_segments', 'product_reorder_points', 'day_plans', 'wholesale_settings', 'storefront_settings', 'storefront_requests',
];

/** Run fn as another role inside the current transaction, then switch back. */
export async function asRole(db, role, fn, back = 'authenticated') {
  await db.query(`SET LOCAL ROLE ${role}`);
  try {
    return await fn();
  } finally {
    await db.query(`SET LOCAL ROLE ${back}`);
  }
}

/** Expect a query to fail with a given SQLSTATE inside a savepoint. */
export async function expectSqlError(db, sql, params, code) {
  await db.query('SAVEPOINT expect_err');
  try {
    await db.query(sql, params);
  } catch (e) {
    await db.query('ROLLBACK TO SAVEPOINT expect_err');
    if (code && e.code !== code) throw new Error(`expected SQLSTATE ${code}, got ${e.code}: ${e.message}`);
    return e;
  }
  throw new Error(`expected an error from: ${sql}`);
}

/**
 * Empties smart_suggestions inside the caller's (rolled-back) transaction. Outcome rows from the
 * nightly job reference suggestions, so they go first. Needs a role that may delete both.
 */
export async function clearSuggestions(db) {
  await db.query('DELETE FROM public.action_outcome_logs WHERE suggestion_id IS NOT NULL');
  await db.query('DELETE FROM public.smart_suggestions');
}

/**
 * Tests about GR-06 pricing: make every customer's price sensitivity 'unknown' (migration 0029)
 * so the band does not block the step under test. Upsert: a seller may have no settings row yet.
 * Needs a role that may write analytics_settings (superuser inside the rolled-back transaction).
 */
/**
 * Sets the seller's measured no-incentive campaigns aside, so message uplift falls back to the configured
 * unproven default: the seed's one winback campaign is not significant and gives 0 pp since migration 0040.
 * For tests about the ladder or the execution flow, not about the measured uplift. Superuser, rolled back.
 */
export async function unprovenMessageUplift(db, sellerId) {
  await db.query(`UPDATE public.action_outcome_logs o SET outcome = 'insufficient_sample'
    FROM public.campaigns c WHERE c.id = o.action_id AND o.seller_id = $1 AND o.action_type = 'campaign'
      AND c.incentive_type IN ('none', 'gift') AND o.outcome IN ('positive', 'not_positive')`, [sellerId]);
}

export async function ignorePriceSensitivity(db, sellerId) {
  await db.query(`INSERT INTO public.analytics_settings (seller_id, price_sensitivity_min_orders) VALUES ($1, 50)
    ON CONFLICT (seller_id) DO UPDATE SET price_sensitivity_min_orders = 50`, [sellerId]);
}

/**
 * Snapshots are reused only while no sale changed in the 15 minutes before them (0122). Right after the seed (CI)
 * every invoice is "new"; tests about reuse move this store's change times an hour back, inside their own
 * rolled-back transaction (triggers off for that update only: it changes no business data).
 */
export async function ageSalesData(db, sellerId, back = 'authenticated') {
  await asRole(db, 'none', async () => {
    await db.query("SET LOCAL session_replication_role = replica");
    for (const t of ['invoices', 'products', 'analytics_settings']) {
      await db.query(`UPDATE public.${t} SET updated_at = updated_at - interval '1 hour' WHERE seller_id = $1 AND updated_at > now() - interval '1 hour'`, [sellerId]);
    }
    await db.query("UPDATE public.invoices SET created_at = created_at - interval '1 hour' WHERE seller_id = $1 AND created_at > now() - interval '1 hour'", [sellerId]);
    await db.query("SET LOCAL session_replication_role = origin");
  }, back);
}

// Fixture for a centrally allocated coach. End-user roles cannot perform this assignment.
export async function provisionCoach(db, phone) {
  const {rows:[{seller}]}=await db.query('select app.current_seller_id() seller');
  return asRole(db,'none',async()=> (await db.query('select app.operator_support_member($1,app.normalize_phone($2)) id',[seller,phone])).rows[0].id);
}

// A positive baseline is a precondition for percentage caps. The fixed demo
// seed ages out of a rolling window, so add a sale inside this test transaction.
export async function recentProfitFixture(db,sellerId) {
  await asRole(db,'none',async()=>{
    await db.query(`INSERT INTO public.invoices(seller_id,order_number,status,subtotal,total_amount,net_profit,purchased_at)
      VALUES ($1,'GOAL-BASELINE-TEST','completed',9000000,9000000,3000000,now()-interval '10 days')`,[sellerId]);
    await db.query('DELETE FROM public.goal_levers_cache WHERE seller_id=$1',[sellerId]);
  });
}
