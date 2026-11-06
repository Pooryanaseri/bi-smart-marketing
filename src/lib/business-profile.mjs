// The store's business profile (migration 0093): the onboarding questions' choices, and what the menu shows for the
// kind of store. Pure functions, shared by the pages and the tests.
import { FA_DIGITS, latinDigit } from './digits.mjs';
import { KITS } from './industry-kits.mjs';

/** the kinds of store (0093, 0157): src/lib/industry-kits.mjs holds what each one gets */
/** @type {Record<string, string>} */
export const INDUSTRIES = Object.fromEntries(Object.entries(KITS).map(([k, v]) => [k, v.label]));
/** @type {Record<string, string>} */
export const CHANNELS = {
  in_store: 'فروشگاه حضوری',
  social: 'اینستاگرام و پیام‌رسان‌ها',
  website: 'سایت فروشگاهی',
  phone: 'تلفنی',
  wholesale: 'فروش به همکار (عمده)',
};
/** @type {Record<string, string>} */
export const CYCLES = {
  weekly: 'هر هفته',
  monthly: 'هر ماه',
  quarterly: 'هر سه ماه',
  half_yearly: 'هر شش ماه',
  yearly: 'سالی یک بار یا کمتر',
};
/** @type {Record<string, string>} */
export const CUSTOMER_TYPES = { consumer: 'مصرف‌کننده', business: 'کسب‌وکارها (همکار)', both: 'هر دو' };

/** How often a customer of this industry usually buys again: the default answer (same as the database's). */
/** @type {Record<string, string>} */
export const DEFAULT_CYCLE = Object.fromEntries(Object.entries(KITS).map(([k, v]) => [k, v.cycle]));

/** analytics_settings columns a preset sets, with their Persian names (evidence of a change) */
/** @type {Record<string, string>} */
export const SETTING_LABELS = {
  r_recent_days: 'مشتری فعال تا (روز از آخرین خرید)',
  r_at_risk_days: 'در خطر ریزش از (روز)',
  r_churned_days: 'ریزش‌کرده از (روز)',
  rfm_window_days: 'بازه تحلیل مشتری (روز)',
  f_high: 'خرید زیاد از (تعداد در بازه)',
  dead_stock_days: 'کالای راکد پس از (روز بدون فروش)',
  velocity_window_days: 'بازه سرعت فروش (روز)',
  restock_cover_days: 'هشدار سفارش وقتی موجودی کمتر از (روز فروش)',
  mb_window_days: 'بازه تحلیل سبد خرید (روز)',
};

/** analytics_settings column defaults (a store without a settings row is analysed with these) */
/** @type {Record<string, number>} */
export const SETTING_DEFAULTS = {
  r_recent_days: 45, r_at_risk_days: 90, r_churned_days: 180, rfm_window_days: 365, f_high: 4,
  dead_stock_days: 90, velocity_window_days: 30, restock_cover_days: 14, mb_window_days: 180,
};

/** @type {Record<string, string>} */
const PAGE_LABELS = {
  '/carts': 'سبد نیمه‌کاره سایت', '/models': 'مدل‌های پیش‌بینی', '/replenishment': 'خرید دوباره', '/calendar': 'تقویم مناسبت‌ها',
  '/competitors': 'قیمت رقبا', '/wholesale': 'قیمت عمده', '/gifts': 'هدیه و استوری', '/content': 'پیشنهاد و محتوای هفته', '/basket': 'سبد و باندل',
};

/**
 * Pages that go into the folded «پیشرفته» group for this store, each with why. Without a profile: the old default
 * (no web shop known, technical model details). Nothing is hidden: every page stays one click away.
 * @param {null | { industry_key: string, sales_channels: string[], purchase_cycle: string, customer_type: string, seasonal: boolean }} p
 * @returns {{ href: string, label: string, why: string }[]}
 */
export function foldedPages(p) {
  return folded(p).map((f) => ({ ...f, label: PAGE_LABELS[f.href] }));
}
/** @param {Parameters<typeof foldedPages>[0]} p */
function folded(p) {
  const out = [{ href: '/models', why: 'جزئیات فنی مدل‌ها' }];
  if (!p) return [{ href: '/carts', why: 'سایت فروشگاهی ثبت نشده' }, ...out];
  const kit = KITS[p.industry_key];
  if (!p.sales_channels.includes('website')) out.unshift({ href: '/carts', why: 'سایت فروشگاهی ندارید' });
  // buying again at a product's cycle: consumables bought every week or month; not a TV bought every few years
  if (['half_yearly', 'yearly'].includes(p.purchase_cycle) && !['grocery', 'beauty', 'cafe'].includes(p.industry_key)) {
    out.push({ href: '/replenishment', why: 'مشتریان کمتر از شش ماه یک بار دوباره می‌خرند' });
  }
  // occasion campaigns (Nowruz, Yalda) are for consumers; a store that sells only to businesses rarely uses them
  if (p.customer_type === 'business' && !p.seasonal) out.push({ href: '/calendar', why: 'فروش فقط به همکار و بدون فصل' });
  // what this kind of store rarely uses (industry-kits.mjs): competitor prices are not online for a cafe, …
  for (const href of kit?.fold ?? []) {
    if (!out.some((f) => f.href === href)) out.push({ href, why: `کمتر به کار «${kit.label}» می‌آید` });
  }
  // a tool the kind features is never folded (an optician's yearly cycle still wants lens reminders)
  const featured = new Set(kit?.featured ?? []);
  return out.filter((f) => !featured.has(f.href));
}

/**
 * Parses the onboarding form. Returns the profile for apply_business_profile, or an error key.
 * @param {(name: string) => string | null} get
 * @param {(name: string) => string[]} getAll
 */
export function parseProfileForm(get, getAll) {
  const industry = get('industry') ?? '';
  if (!(industry in INDUSTRIES)) return { error: 'industry' };
  const cycle = get('cycle') || DEFAULT_CYCLE[industry];
  if (!(cycle in CYCLES)) return { error: 'cycle' };
  const channels = [...new Set(getAll('channels'))];
  if (channels.some((c) => !(c in CHANNELS))) return { error: 'channels' };
  const customerType = get('customerType') || 'consumer';
  if (!(customerType in CUSTOMER_TYPES)) return { error: 'customerType' };
  const rawTicket = (get('avgTicket') ?? '').replace(/[٬,\s]/g, '').replace(FA_DIGITS, latinDigit);
  let avgTicket = null;
  if (rawTicket) {
    if (!/^\d{1,14}$/.test(rawTicket) || Number(rawTicket) <= 0) return { error: 'avgTicket' };
    avgTicket = Number(rawTicket);
  }
  return {
    profile: {
      industry_key: industry, purchase_cycle: cycle, sales_channels: channels, customer_type: customerType, avg_ticket: avgTicket,
      has_inventory: get('hasInventory') === 'on', seasonal: get('seasonal') === 'on',
    },
  };
}
