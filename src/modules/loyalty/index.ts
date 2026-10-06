import type { PoolClient } from 'pg';

/** Loyalty (migration 0030, PDF §12). Rules live in SQL; this module reads and forwards. */
export interface LoyaltyTier { code: string; name: string; min_points: number; benefits: Record<string, unknown> }
export interface LoyaltyAccount {
  points_balance: number; lifetime_points: number; tier: string | null; tier_expires_at: string | null;
  tier_name: string | null; benefits: Record<string, unknown>; next_tier: LoyaltyTier | null; qualifying_points: number;
  program: { point_value_toman: number; min_redeem_points: number; toman_per_point: number; tier_window_days: number } | null;
}

export async function getTiers(db: PoolClient): Promise<LoyaltyTier[]> {
  return (await db.query('SELECT code, name, min_points, benefits FROM public.loyalty_tiers ORDER BY min_points')).rows;
}

export async function getLoyaltyAccount(db: PoolClient, customerId: string): Promise<LoyaltyAccount | null> {
  const a = (await db.query(
    `SELECT a.id, a.points_balance, a.lifetime_points, a.tier, a.tier_expires_at, t.name AS tier_name, t.benefits
       FROM public.loyalty_accounts a LEFT JOIN public.loyalty_tiers t ON t.seller_id = a.seller_id AND t.code = a.tier
      WHERE a.customer_id = $1`, [customerId])).rows[0];
  if (!a) return null;
  const program = (await db.query('SELECT point_value_toman, min_redeem_points, toman_per_point, tier_window_days FROM public.loyalty_programs')).rows[0] ?? null;
  const q = (await db.query(
    `SELECT coalesce(sum(points), 0)::int AS n FROM public.loyalty_transactions t
      WHERE t.loyalty_account_id = $1 AND t.transaction_type = 'earn' AND t.earned_at >= now() - make_interval(days => $2)
        AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions x WHERE x.idempotency_key = 'reverse:invoice:' || t.source_entity_id)`,
    [a.id, program?.tier_window_days ?? 365])).rows[0].n;
  const tiers = await getTiers(db);
  const current = tiers.find((t) => t.code === a.tier)?.min_points ?? -1;
  return {
    points_balance: a.points_balance, lifetime_points: a.lifetime_points, tier: a.tier, tier_expires_at: a.tier_expires_at,
    tier_name: a.tier_name, benefits: a.benefits ?? {}, qualifying_points: q, next_tier: tiers.find((t) => t.min_points > current) ?? null,
    program: program && { point_value_toman: Number(program.point_value_toman), min_redeem_points: program.min_redeem_points,
      toman_per_point: Number(program.toman_per_point), tier_window_days: program.tier_window_days },
  };
}

export async function redeemPoints(db: PoolClient, customerId: string, points: number, key: string) {
  return (await db.query('SELECT public.loyalty_redeem($1, $2, $3) AS r', [customerId, points, key])).rows[0].r;
}

export const BENEFIT_LABEL: Record<string, string> = {
  early_access: 'دسترسی زودهنگام', free_shipping: 'ارسال رایگان', gift_wrap: 'بسته‌بندی هدیه',
};
