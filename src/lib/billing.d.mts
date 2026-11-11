export const MONTHS: number[];
export function gatewayName(env?: Record<string, string | undefined>): 'zarinpal' | 'sandbox' | null;
export interface Gateway {
  name: 'zarinpal' | 'sandbox';
  request(amountRial: number, description: string, callbackUrl: string): Promise<{ ok: true; authority: string; payUrl: string } | { ok: false; error: string }>;
  verify(authority: string, amountRial: number): Promise<{ ok: true; refId: string } | { ok: false; error: string; retry?: boolean }>;
}
export function gatewayFromEnv(env?: Record<string, string | undefined>, fetchImpl?: typeof fetch): Gateway | null;
export function zarinpal(o: { merchantId: string; baseUrl?: string; fetchImpl?: typeof fetch }): Gateway;
export function daysLeft(iso: string | null | undefined, now?: Date): number;
export type SupportLevel = 'monitor' | 'standard' | 'dedicated';
export const SUPPORT_FA: Record<SupportLevel, { title: string; includes: string[] }>;
export function successFee(o: { actual: number; baseline: number; target: number; ratePct: number; capMultiple: number; fixedToman: number }):
  { extra: number; achievement: number; factor: number; uncapped: number; cap: number; fee: number };
export function successTermsText(plan: { success_rate_pct: number | null; success_cap_multiple: number }): string | null;
export const FEE_STATUS_FA: Record<'none' | 'due' | 'paid' | 'waived', string>;
export function feeWhyText(f: {
  evidence?: { reason?: string; uncapped_toman?: number } | null; achievement: number | null; actual: number | null; baseline: number | null;
  extra: number | null; target: number | null; factor: number; rate_pct: number; fee_toman: number; cap_toman: number;
}): string;
export interface StoreSize { band: string; name_fa: string; multiplier: number; invoices: number; days: number; monthly_invoices: number | null; basis: 'new_store' | 'short_history' | 'last_90_days';
  lines?: number; lines_per_invoice?: number; equivalent_invoices?: number; measured_by?: 'invoices' | 'lines'; industry?: string | null }
export function sizeText(size: StoreSize | null | undefined): string | null;
export interface TierSignals { minutes: number | null; sold: number; noCost: number; customers: number; reachable: number; unusedTools: number | null; members: number; band: string | null }
export function recommendTier(s: TierSignals): { tier: 'base' | 'support' | 'premium'; needs: string[]; why: string[] };
