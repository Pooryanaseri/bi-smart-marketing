import type { HoldoutEffect } from '../modules/uplift';

export function forecastGate(
  asOf: string,
  issued: string,
  error: number | null | undefined,
  values: number[],
) {
  const age = (Date.parse(asOf) - Date.parse(issued)) / 86400000;
  if (!(age >= 0 && age <= 7)) return 'پیش‌بینی تازه نیست';
  if (values.length < 4 || !values.slice(0, 4).every(Number.isFinite)) return 'چهار هفته کامل در دسترس نیست';
  if (error == null || !Number.isFinite(error) || error < 0) return 'خطای آزمون گذشته مشخص نیست';
  return error >= 0.3 ? 'خطای آزمون گذشته حداقل ۳۰٪ است' : '';
}

export function economicEffect(h: HoldoutEffect, costs: number[]) {
  const { marketed: n, total_incremental_net: net, net_lo: lo, net_hi: hi } = h;
  if (
    h.status !== 'measured' ||
    !n ||
    n < 1 ||
    net == null ||
    lo == null ||
    hi == null ||
    lo > hi ||
    ![n, net, lo, hi].every(Number.isFinite) ||
    costs.length !== 3 ||
    !costs.every((c) => Number.isSafeInteger(c) && c >= 0)
  )
    return null;
  const sum = costs.reduce((a, b) => a + b, 0);
  if (!Number.isSafeInteger(sum)) return null;
  // Per-person limits are rounded to whole tomans by the RPC. Round outwards.
  const low = Math.floor((lo - 0.5) * n) - sum,
    high = Math.ceil((hi + 0.5) * n) - sum;
  return { value: net - sum, low, high, status: low > 0 ? 'positive' : high < 0 ? 'negative' : 'unknown' };
}

export function acquisitionTrial<T extends string>(
  rows: { channel: T; new_customers: number; spend: number; ltv_cac: number | null; cac: number | null }[],
) {
  const total = rows.reduce((s, x) => s + x.new_customers, 0);
  const missing = rows.find((x) => x.channel === 'unknown')?.new_customers ?? 0;
  if (!total || missing / total > 0.4) return { missing, total, source: null };
  const source =
    rows
      .filter(
        (x) =>
          x.channel !== 'unknown' &&
          x.new_customers >= 10 &&
          x.spend > 0 &&
          x.cac != null &&
          x.cac > 0 &&
          x.ltv_cac != null &&
          x.ltv_cac >= 3,
      )
      .sort((a, b) => b.ltv_cac! - a.ltv_cac!)[0] ?? null;
  return { missing, total, source };
}
