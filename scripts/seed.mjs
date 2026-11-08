#!/usr/bin/env node
// Deterministic, idempotent Persian sample data (synthetic — no real PII).
//
//   node scripts/seed.mjs            upsert the dataset into DATABASE_URL (local only)
//   node scripts/seed.mjs --dry-run  print the per-table counts without writing
//
// Determinism: every entity gets a fixed UUID derived from a stable key, and all
// randomness comes from a PRNG seeded by that same key. Dates are anchored to
// SEED_ANCHOR, not to "today". Re-running upserts the exact same rows, so the
// row counts never grow (verified by tests/seed.test.mjs).
//
// Negative data for GR-08: cancelled / fraudulent / invalid invoices are
// inserted on purpose (large, recent amounts) — every analytic must ignore them.
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { assertLocalOrOverride, databaseUrl } from './lib/db-guard.mjs';

// The day the sample history ends: fixed for the tests and CI; a demo is anchored to the day it is built
// (SEED_ANCHOR=YYYY-MM-DD, set by demo:setup and db:demo-file), so its dates are today's.
export const SEED_ANCHOR = /^\d{4}-\d{2}-\d{2}$/.test(process.env.SEED_ANCHOR?.trim() ?? '') ? process.env.SEED_ANCHOR.trim() : '2026-10-01';
const ANCHOR_MS = Date.parse(`${SEED_ANCHOR}T00:00:00Z`);
const DAY = 86_400_000;
const HISTORY_DAYS = 540;

// ---------------------------------------------------------------------------
// deterministic primitives
// ---------------------------------------------------------------------------
export function seedUuid(key) {
  const h = createHash('sha1').update(`bi-seed:${key}`).digest();
  h[6] = (h[6] & 0x0f) | 0x50; // version 5
  h[8] = (h[8] & 0x3f) | 0x80; // RFC 4122 variant
  const x = h.subarray(0, 16).toString('hex');
  return `${x.slice(0, 8)}-${x.slice(8, 12)}-${x.slice(12, 16)}-${x.slice(16, 20)}-${x.slice(20)}`;
}

function rngFor(key) {
  let a = createHash('sha1').update(`rng:${key}`).digest().readUInt32LE(0);
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}
/** Same as SQL app.campaign_bucket: first 28 bits of md5("campaign:customer") mod 100. */
export function campaignBucket(campaignId, customerId) {
  return parseInt(createHash('md5').update(`${campaignId}:${customerId}`).digest('hex').slice(0, 7), 16) % 100;
}
const between = (rng, lo, hi) => lo + Math.floor(rng() * (hi - lo + 1));
const at = (daysAgo, rng) => new Date(ANCHOR_MS - daysAgo * DAY + between(rng, 9, 20) * 3_600_000).toISOString();
const money = (n) => Math.round(n);

// ---------------------------------------------------------------------------
// catalog definitions
// archetype drives inventory behaviour:
//   steady       regular seller, ample stock
//   fast_low     demand ramps up, stock kept at ~8 days of cover  -> Restock Alert
//   slow         rare but recent sales                            -> Velocity Low
//   dead         sold only in the distant past, stock remains     -> Stock Dead
//   never_sold   received 100 days ago, never sold                -> Stock Dead
// ---------------------------------------------------------------------------
const SELLERS = [
  {
    key: 'negarin',
    name: 'پوشاک نگارین',
    profile: { industry: 'پوشاک', city: 'تهران', region: 'تهران' },
    prefix: 'NG',
    categories: ['پیراهن و شومیز', 'شلوار و مانتو', 'اکسسوری', 'کفش'],
    products: [
      ['P01', 'شومیز نخی سفید', 0, 380_000, 690_000, 'steady'],
      ['P02', 'شلوار جین راسته', 1, 520_000, 950_000, 'steady'],
      ['P03', 'شال نخی طرح‌دار', 2, 120_000, 260_000, 'fast_low'],
      ['P04', 'کفش اسپرت چرمی', 3, 1_100_000, 1_890_000, 'steady'],
      ['P05', 'کمربند چرمی', 2, 150_000, 320_000, 'slow'],
      ['P06', 'کت مخمل زمستانه', 1, 1_400_000, 2_450_000, 'dead'],
      ['P07', 'جوراب نخی (بسته سه‌تایی)', 2, 45_000, 110_000, 'steady'],
      ['P08', 'مانتو کتان', 1, 900_000, 1_650_000, 'steady'],
      ['P09', 'کیف دوشی', 2, 600_000, 1_150_000, 'steady'],
      ['P10', 'عینک آفتابی', 2, 350_000, 750_000, 'never_sold'],
      ['P11', 'تی‌شرت پنبه‌ای', 0, 180_000, 390_000, 'steady'],
      ['P12', 'دستکش چرمی', 2, 200_000, 450_000, 'slow'],
    ],
    // Market Basket scenario: buyers of the antecedent often add the consequent.
    complements: { P04: 'P07', P02: 'P11' }, // sneakers -> socks, jeans -> t-shirt
    members: [['owner', 'owner', true], ['staff', 'staff', true]], // demo login accounts
    messaging: { messaging_enabled: true }, // demo only — the kill switch is OFF by default
    events: [
      ['autumn-sale', 'حراج پاییزه', '2026-10-10', '2026-10-20', 'promotion'],
      ['yalda', 'شب یلدا', '2026-12-21', null, 'holiday'],
    ],
    campaigns: [
      {
        key: 'winback', name: 'بازگشت مشتریان در معرض ریزش', objective: 'winback',
        // the PDF §5 groups leave many customers outside them (0165: Regular / Dormant); a win-back reaches them too
        audience: { segments: ['At Risk', 'Churned', 'Regular', 'Dormant'] }, channel: 'sms', control_group_pct: 30,
        attribution_window_days: 21, incentive_type: 'none', incentive_discount_pct: 0, expected_uplift_pct: 0,
        message: 'سلام، مدتی است از شما خبری نداریم. مجموعه پاییزه نگارین رسیده است؛ هر وقت فرصت داشتید خوشحال می‌شویم سری بزنید.',
        // synthetic post-campaign behaviour used ONLY to give the measurement something real to measure
        start: '2026-09-01T06:30:00Z', response: { treatment: 0.4, control: 0.08 },
      },
      {
        key: 'vip-discount', name: 'تخفیف ۲۰٪ ویژه مشتریان VIP', objective: 'retention',
        audience: { segments: ['VIP'] }, channel: 'sms', control_group_pct: 20, attribution_window_days: 14,
        incentive_type: 'discount', incentive_discount_pct: 20, expected_uplift_pct: 5,
        message: 'از همراهی شما سپاسگزاریم؛ برای خرید بعدی‌تان ۲۰٪ تخفیف در نظر گرفته‌ایم.',
      },
      {
        key: 'autumn-cross-sell', name: 'پیشنهاد حراج پاییزه به مشتریان فرصت رشد', objective: 'cross_sell',
        audience: { segments: ['Opportunity'] }, channel: 'sms', control_group_pct: 20, attribution_window_days: 14,
        incentive_type: 'discount', incentive_discount_pct: 5, expected_uplift_pct: 10, event: 'autumn-sale',
        message: 'در حراج پاییزه نگارین (۱۸ تا ۲۸ مهر) خرید بعدی شما ۵٪ تخفیف دارد؛ فقط تا پایان حراج.',
      },
    ],
    customers: { vip: 6, opportunity: 14, new: 8, at_risk: 30, churned: 30, oneoff_old: 4, no_purchase: 6, big_first: 4 },
  },
  {
    key: 'arian',
    name: 'خانه و آشپزخانه آرین',
    profile: { industry: 'لوازم خانه', city: 'اصفهان', region: 'اصفهان' },
    prefix: 'AR',
    categories: ['آشپزخانه', 'دکوراسیون', 'منسوجات'],
    products: [
      ['P01', 'ماگ سرامیکی', 0, 90_000, 210_000, 'fast_low'],
      ['P02', 'قابلمه استیل', 0, 1_200_000, 2_100_000, 'steady'],
      ['P03', 'کوسن مخمل', 2, 160_000, 340_000, 'steady'],
      ['P04', 'گلدان سفالی', 1, 220_000, 480_000, 'dead'],
      ['P05', 'روتختی دونفره', 2, 950_000, 1_750_000, 'steady'],
      ['P06', 'فنجان و نعلبکی', 0, 140_000, 300_000, 'slow'],
      ['P07', 'تابلو بوم', 1, 700_000, 1_400_000, 'never_sold'],
      ['P08', 'سرویس قاشق و چنگال', 0, 800_000, 1_450_000, 'steady'],
      ['P09', 'فرش دستباف کوچک', 1, 3_500_000, 5_900_000, 'steady'],
      ['P10', 'شمع معطر', 1, 70_000, 180_000, 'steady'],
    ],
    complements: { P02: 'P08', P05: 'P03' }, // pot -> cutlery set, bedspread -> velvet cushion
    members: [['owner', 'owner', true], ['staff', 'staff', true]],
    customers: { vip: 4, opportunity: 8, new: 5, at_risk: 5, churned: 5, oneoff_old: 2, no_purchase: 3, big_first: 2 },
  },
];

const FIRST_NAMES = ['مریم', 'علی', 'زهرا', 'رضا', 'فاطمه', 'حسین', 'سارا', 'محمد', 'نرگس', 'امیر', 'الهام', 'مهدی', 'نازنین', 'سعید', 'لیلا', 'پویا', 'شیما', 'کاوه', 'آزاده', 'بهرام'];
const LAST_NAMES = ['احمدی', 'محمدی', 'حسینی', 'رضایی', 'کریمی', 'موسوی', 'جعفری', 'صادقی', 'رحیمی', 'نوری', 'قاسمی', 'یزدانی', 'افشار', 'تهرانی', 'شریفی'];
const CITIES = ['تهران', 'اصفهان', 'شیراز', 'مشهد', 'تبریز', 'کرج', 'رشت', 'یزد'];

// ---------------------------------------------------------------------------
// purchase schedules per customer archetype (days before SEED_ANCHOR)
// ---------------------------------------------------------------------------
function schedule(archetype, rng) {
  const days = [];
  const walk = (start, lo, hi, stopAt) => {
    for (let d = start; d >= stopAt; d -= between(rng, lo, hi)) days.push(d);
  };
  switch (archetype) {
    case 'vip': walk(between(rng, 300, 480), 18, 30, 1); break;
    case 'opportunity': walk(between(rng, 200, 380), 40, 70, 1); break;
    case 'new': {
      const first = between(rng, 12, 60);
      days.push(first);
      if (rng() < 0.5) days.push(between(rng, 2, first - 5));
      break;
    }
    case 'at_risk': walk(between(rng, 260, 400), 25, 38, between(rng, 100, 130)); break;
    case 'churned': walk(between(rng, 420, 520), 30, 60, between(rng, 200, 300)); break;
    case 'oneoff_old': days.push(between(rng, 250, 350)); break;
    case 'no_purchase': break;
    // one large, recent first purchase: the PDF's Opportunity segment (M=5, R>=4, F=1)
    case 'big_first': days.push(between(rng, 3, 20)); break;
    default: throw new Error(`unknown archetype ${archetype}`);
  }
  return days;
}

function productWeight(archetype, daysAgo) {
  const progress = 1 - daysAgo / HISTORY_DAYS; // 0 = start of history, 1 = anchor
  switch (archetype) {
    case 'steady': return 2;
    case 'fast_low': return 2 + 8 * progress;
    case 'slow': return 0.7;
    case 'dead': return daysAgo > 200 ? 2 : 0;
    case 'never_sold': return 0;
    default: return 0;
  }
}

function pickProduct(products, daysAgo, rng) {
  const weights = products.map((p) => productWeight(p.archetype, daysAgo));
  const total = weights.reduce((a, b) => a + b, 0);
  let r = rng() * total;
  for (let i = 0; i < products.length; i++) {
    r -= weights[i];
    if (r <= 0 && weights[i] > 0) return products[i];
  }
  return products.find((_, i) => weights[i] > 0);
}

// ---------------------------------------------------------------------------
// dataset builder (pure; also used by tests)
// ---------------------------------------------------------------------------
export function buildDataset() {
  const ds = {
    sellers: [], product_categories: [], products: [], customers: [],
    invoices: [], invoice_items: [], inventory_events: [], return_reasons: [],
    events_calendar: [], messaging_settings: [], campaigns: [], seller_members: [],
    expectations: { customers: {}, products: {}, campaigns: {} },
  };

  for (const s of SELLERS) {
    const sellerId = seedUuid(`seller:${s.key}`);
    ds.sellers.push({ id: sellerId, name: s.name, status: 'active', is_demo: true, ...s.profile, created_at: at(HISTORY_DAYS + 30, rngFor(s.key)) });   // sample stores: the demo login reaches only these (0156)
    for (const [name, role, isDefault] of s.members ?? []) {
      const userId = seedUuid(`user:${s.key}:${name}`);
      ds.seller_members.push({ id: seedUuid(`member:${s.key}:${name}`), seller_id: sellerId, user_id: userId, role, is_default: isDefault });
    }

    const catIds = s.categories.map((name, i) => {
      const id = seedUuid(`cat:${s.key}:${i}`);
      ds.product_categories.push({ id, seller_id: sellerId, name, parent_id: null, created_at: at(HISTORY_DAYS + 20, rngFor(id)) });
      return id;
    });

    const products = s.products.map(([code, name, cat, cost, sale, archetype]) => {
      const p = {
        id: seedUuid(`product:${s.key}:${code}`), seller_id: sellerId, category_id: catIds[cat],
        sku: `${s.prefix}-${code}`, name, cost_price: cost, sale_price: sale, is_active: true,
        created_at: at(HISTORY_DAYS + 10, rngFor(code)), archetype,
      };
      ds.expectations.products[p.id] = { sku: p.sku, archetype };
      return p;
    });
    ds.products.push(...products.map(({ archetype: _a, ...p }) => p));
    const bySku = new Map(products.map((p) => [p.sku, p]));
    const complementOf = new Map(
      Object.entries(s.complements ?? {}).map(([a, b]) => [bySku.get(`${s.prefix}-${a}`).id, bySku.get(`${s.prefix}-${b}`)])
    );
    ds.expectations.complements = [
      ...(ds.expectations.complements ?? []),
      ...[...complementOf].map(([ant, con]) => ({ seller: s.key, antecedent: ant, consequent: con.id })),
    ];

    // customers + invoices
    let customerNo = 0;
    let orderNo = 0;
    const unitsSold30 = new Map(products.map((p) => [p.id, 0]));
    const unitsSoldTotal = new Map(products.map((p) => [p.id, 0]));

    // One invoice; `only` pins the basket to a single product (walk-in sales).
    // orderNumber: own numbering for customers added later, so existing order numbers never shift on re-seed
    function addInvoice({ customerId, archetype: basket, daysAgo, status, key, inflate = 1, only = null, fixedQty = null, orderNumber = null }) {
      if (!orderNumber) orderNo++;
      const irng = rngFor(`invoice:${s.key}:${key}`);
      const invoiceId = seedUuid(`invoice:${s.key}:${key}`);
      const purchasedAt = at(daysAgo, irng);
      const big = basket === 'vip';
      const lines = only ? 1 : between(irng, big ? 2 : 1, big ? 4 : 2);
      const discounted = irng() < 0.25;
      const merged = new Map();
      for (let l = 0; l < lines; l++) {
        const p = only ?? pickProduct(products, daysAgo, irng);
        const qty = fixedQty ?? between(irng, 1, big ? 2 : 1) * inflate;
        merged.set(p, (merged.get(p) ?? 0) + qty);
      }
      // Complementary add-on (70%), never for single-product walk-ins.
      if (!only) {
        for (const p of [...merged.keys()]) {
          const complement = complementOf.get(p.id);
          if (complement && !merged.has(complement) && irng() < 0.7) merged.set(complement, 1);
        }
      }
      let subtotal = 0, discount = 0, netProfit = 0, lineNo = 0;
      for (const [p, qty] of merged) {
        const gross = qty * p.sale_price;
        const lineDiscount = discounted ? money(gross * 0.1) : 0;
        const lineProfit = gross - lineDiscount - qty * p.cost_price;
        subtotal += gross; discount += lineDiscount; netProfit += lineProfit;
        const itemId = seedUuid(`item:${invoiceId}:${lineNo++}`);
        ds.invoice_items.push({
          id: itemId, seller_id: sellerId, invoice_id: invoiceId, product_id: p.id, quantity: qty,
          unit_price: p.sale_price, discount_amount: lineDiscount, cost_price: p.cost_price, net_profit: lineProfit,
        });
        // Stock moves only for real sales (completed or later returned).
        if (status === 'completed' || status === 'returned') {
          ds.inventory_events.push({ id: seedUuid(`inv:sale:${itemId}`), seller_id: sellerId, product_id: p.id, event_type: 'sale', quantity: -qty, occurred_at: purchasedAt });
          if (status === 'returned') {
            ds.inventory_events.push({ id: seedUuid(`inv:return:${itemId}`), seller_id: sellerId, product_id: p.id, event_type: 'return', quantity: qty, occurred_at: at(daysAgo - 3, irng) });
          } else {
            unitsSoldTotal.set(p.id, unitsSoldTotal.get(p.id) + qty);
            if (daysAgo <= 30) unitsSold30.set(p.id, unitsSold30.get(p.id) + qty);
          }
        }
      }
      const shipping = irng() < 0.5 ? 50_000 : 0;
      const tax = money((subtotal - discount) * 0.1);
      ds.invoices.push({
        id: invoiceId, seller_id: sellerId, customer_id: customerId ?? null,
        order_number: orderNumber ?? `${s.prefix}-${String(orderNo).padStart(5, '0')}`, status,
        subtotal, discount_amount: discount, shipping_cost: shipping, tax_amount: tax,
        total_amount: subtotal - discount + shipping + tax, net_profit: netProfit, purchased_at: purchasedAt,
      });
      // why it came back (0085): a stream of its own, so the invoices above never shift; about 1 in 4 left unrecorded
      if (status === 'returned') {
        const u = rngFor(`return-reason:${invoiceId}`)();
        const reason = u < 0.25 ? null : u < 0.5 ? 'size_fit' : u < 0.65 ? 'not_as_described' : u < 0.77 ? 'quality'
          : u < 0.86 ? 'defective' : u < 0.94 ? 'changed_mind' : 'other';
        if (reason) ds.return_reasons.push({ seller_id: sellerId, invoice_id: invoiceId, reason });
      }
    }

    for (const [archetype, count] of Object.entries(s.customers)) {
      for (let i = 0; i < count; i++) {
        customerNo++;
        const code = `${s.prefix}-C${String(customerNo).padStart(3, '0')}`;
        const customerId = seedUuid(`customer:${s.key}:${code}`);
        const rng = rngFor(customerId);
        const days = schedule(archetype, rng);
        const createdDaysAgo = (days.length ? Math.max(...days) : between(rng, 20, 200)) + between(rng, 0, 10);
        ds.customers.push({
          id: customerId, seller_id: sellerId, code,
          first_name: FIRST_NAMES[between(rng, 0, FIRST_NAMES.length - 1)],
          last_name: LAST_NAMES[between(rng, 0, LAST_NAMES.length - 1)],
          // Deliberately non-routable placeholders: never real contact data.
          phone: `000${String(customerNo).padStart(8, '0')}`,
          email: `${code.toLowerCase()}@example.com`,
          birth_date: new Date(Date.UTC(between(rng, 1965, 2003), between(rng, 0, 11), between(rng, 1, 28))).toISOString().slice(0, 10),
          city: CITIES[between(rng, 0, CITIES.length - 1)],
          marketing_consent: rng() < 0.8,
          archived_for_marketing: false,
          created_at: at(createdDaysAgo, rng),
        });
        {
          // per-channel consent (migration 0022): about a quarter of consenting customers agreed to SMS only
          const c = ds.customers.at(-1);
          c.consent_sms = c.marketing_consent;
          c.consent_email = c.marketing_consent && parseInt(seedUuid(`email-consent:${code}`).slice(0, 2), 16) >= 64;
        }
        ds.expectations.customers[customerId] = { code, archetype, sellerKey: s.key };

        days.forEach((daysAgo, n) => {
          // ~1 in 9 purchases of VIP/opportunity customers is later returned
          // (never the latest one, so the archetype's recency is preserved)
          const isLatest = n === days.length - 1;
          const returned = (archetype === 'vip' || archetype === 'opportunity') && !isLatest && between(rng, 1, 9) === 1;
          if (archetype === 'big_first') {
            addInvoice({ customerId, archetype: 'vip', daysAgo, status: 'completed', key: `${code}:${n}`, inflate: 8,
                         orderNumber: `${s.prefix}-B${String(i + 1).padStart(3, '0')}` });
            return;
          }
          addInvoice({ customerId, archetype, daysAgo, status: returned ? 'returned' : 'completed', key: `${code}:${n}` });
        });

        // GR-08 negative data: large, recent, invalid invoices.
        if (archetype === 'churned' && i < 3) {
          addInvoice({ customerId, archetype: 'vip', daysAgo: 4 + i, status: ['cancelled', 'fraudulent', 'invalid'][i], key: `${code}:neg`, inflate: 12 });
        }
        if (archetype === 'new' && i === 0) {
          addInvoice({ customerId, archetype: 'vip', daysAgo: 2, status: 'fraudulent', key: `${code}:neg`, inflate: 20 });
        }

      }
    }

    // Calendar, messaging settings and campaigns (all campaigns start as draft;
    // the workflow functions move them forward — see scripts/demo-campaigns.mjs).
    const eventIds = {};
    for (const [key, title, from, to, type] of s.events ?? []) {
      eventIds[key] = seedUuid(`event:${s.key}:${key}`);
      ds.events_calendar.push({ id: eventIds[key], seller_id: sellerId, title, event_date: from, end_date: to, type });
    }
    if (s.messaging) ds.messaging_settings.push({ seller_id: sellerId, ...s.messaging });
    for (const camp of s.campaigns ?? []) {
      const campaignId = seedUuid(`campaign:${s.key}:${camp.key}`);
      const { key: _k, start, response, event, ...cols } = camp;
      ds.campaigns.push({ id: campaignId, seller_id: sellerId, ...cols, calendar_event_id: event ? eventIds[event] : null, status: 'draft' });
      ds.expectations.campaigns[camp.key] = { id: campaignId, sellerId, start: start ?? null };
      if (!response) continue;
      // Synthetic behaviour after the campaign start: consenting at-risk/churned
      // customers buy again with a higher probability in treatment than control.
      const startDaysAgo = (ANCHOR_MS - Date.parse(start)) / DAY;
      for (const cust of ds.customers.filter((c) => c.seller_id === sellerId && c.marketing_consent)) {
        const exp = ds.expectations.customers[cust.id];
        if (!['churned', 'oneoff_old'].includes(exp.archetype)) continue;
        const group = campaignBucket(campaignId, cust.id) < camp.control_group_pct ? 'control' : 'treatment';
        const rrng = rngFor(`response:${campaignId}:${cust.id}`);
        if (rrng() < response[group]) {
          const daysAgo = Math.floor(startDaysAgo) - between(rrng, 2, camp.attribution_window_days - 2);
          addInvoice({ customerId: cust.id, archetype: 'opportunity', daysAgo, status: 'completed', key: `${exp.code}:${camp.key}` });
          exp.responder = true;
        }
      }
    }

    // Anonymous walk-in sales of fast movers: occasional single units until two
    // weeks ago, then three units every day — demand is clearly accelerating
    // (Restock Alert scenario). No customer, so RFM is unaffected.
    for (const p of products.filter((x) => x.archetype === 'fast_low')) {
      for (let d = 60; d >= 1; d--) {
        const recent = d <= 14;
        if (recent || rngFor(`walkin:${p.id}:${d}`)() < 0.5) {
          addInvoice({ archetype: 'walk_in', daysAgo: d, status: 'completed', key: `walkin:${p.sku}:${d}`, only: p, fixedQty: recent ? 3 : 1 });
        }
      }
    }

    // Opening stock: enough to cover every sale, plus a target on-hand at the anchor.
    for (const p of products) {
      const v30 = unitsSold30.get(p.id) / 30;
      const target = {
        steady: Math.ceil(v30 * 60) + 10,
        fast_low: Math.max(2, Math.round(v30 * 8)),
        slow: 12,
        dead: 25,
        never_sold: 30,
      }[p.archetype];
      const receiptDaysAgo = p.archetype === 'never_sold' ? 100 : HISTORY_DAYS;
      ds.inventory_events.push({
        id: seedUuid(`inv:opening:${p.id}`), seller_id: sellerId, product_id: p.id, event_type: 'receipt',
        quantity: unitsSoldTotal.get(p.id) + target, occurred_at: at(receiptDaysAgo, rngFor(`receipt:${p.id}`)),
      });
    }
  }
  return ds;
}

// ---------------------------------------------------------------------------
// writer
// ---------------------------------------------------------------------------
const TABLE_ORDER = [
  'sellers', 'seller_members', 'product_categories', 'products', 'customers', 'invoices', 'invoice_items', 'inventory_events',
  'return_reasons', 'events_calendar', 'messaging_settings', 'campaigns',
];
// Insert-once tables: a re-seed must not rewind campaign workflow state or settings.
// Return reasons are the store's record once stored (a member may correct them).
const INSERT_ONCE = new Set(['events_calendar', 'messaging_settings', 'campaigns', 'return_reasons']);
const KEY_COLUMN = { messaging_settings: 'seller_id', return_reasons: 'seller_id, invoice_id' };
// Consent is owned by the customer once stored: a re-seed must never re-grant it
// (the database refuses consent re-grants without evidence anyway).
const KEEP_ON_UPDATE = { customers: ['marketing_consent', 'consent_sms', 'consent_email', 'archived_for_marketing'] };
// An erased customer (migration 0014) stays anonymised: a re-seed never restores PII.
const UPDATE_WHERE = { customers: 'public.customers.erased_at IS NULL' };

async function upsert(client, table, rows) {
  if (rows.length === 0) return;
  const cols = Object.keys(rows[0]);
  const key = KEY_COLUMN[table] ?? 'id';
  const keep = KEEP_ON_UPDATE[table] ?? [];
  const updates = cols.filter((c) => c !== key && !keep.includes(c)).map((c) => `${c} = EXCLUDED.${c}`).join(', ');
  const where = UPDATE_WHERE[table] ? ` WHERE ${UPDATE_WHERE[table]}` : '';
  const onConflict = INSERT_ONCE.has(table) ? `ON CONFLICT (${key}) DO NOTHING` : `ON CONFLICT (${key}) DO UPDATE SET ${updates}${where}`;
  for (let i = 0; i < rows.length; i += 250) {
    const chunk = rows.slice(i, i + 250);
    const params = [];
    const tuples = chunk.map((r) => `(${cols.map((c) => { params.push(r[c]); return `$${params.length}`; }).join(', ')})`);
    await client.query(
      `INSERT INTO public.${table} (${cols.join(', ')}) VALUES ${tuples.join(', ')} ${onConflict}`,
      params
    );
  }
}

export async function seed(client, ds = buildDataset()) {
  await client.query('BEGIN');
  try {
    for (const t of TABLE_ORDER) await upsert(client, t, ds[t]);
    await client.query('COMMIT');
  } catch (e) {
    await client.query('ROLLBACK');
    throw e;
  }
}

async function main() {
  const ds = buildDataset();
  const counts = Object.fromEntries(TABLE_ORDER.map((t) => [t, ds[t].length]));
  if (process.argv.includes('--dry-run')) {
    console.table(counts);
    return;
  }
  const url = databaseUrl();
  assertLocalOrOverride(url, { action: 'seed', overrideFlag: '--allow-nonlocal' });
  const client = new pg.Client({ connectionString: url });
  await client.connect();
  try {
    await seed(client, ds);
    const rows = [];
    for (const t of TABLE_ORDER) {
      const r = await client.query(
        t === 'sellers'
          ? `SELECT s.name AS seller, count(*)::int AS n FROM public.sellers s GROUP BY 1`
          : `SELECT s.name AS seller, count(*)::int AS n FROM public.${t} x JOIN public.sellers s ON s.id = x.seller_id GROUP BY 1`
      );
      for (const { seller, n } of r.rows) rows.push({ table: t, seller, rows: n });
    }
    console.log(`✓ seed applied (anchor ${SEED_ANCHOR}, deterministic keys, upsert)`);
    console.table(rows);
  } finally {
    await client.end();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ seed: ${e.message}`);
    process.exit(1);
  });
}
