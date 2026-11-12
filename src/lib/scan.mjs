// «اسکن رایگان»: what a store's own sales file says, before it signs up. Pure (tested in tests/scan.test.mjs), in memory
// only: the file is never stored. Every finding is a count or a sum from the file itself, relative to the file's last
// date; nothing is forecast.
import { customerKey } from './sales-file.mjs';

const DAY = 86400000;
const days = (a, b) => Math.round((Date.parse(b) - Date.parse(a)) / DAY);

/** @param {import('./sales-file.mjs').SaleLine[]} lines */
export function scanLines(lines) {
  if (!lines.length) return null;
  const dates = lines.map((l) => l.date).sort();
  const from = dates[0], to = dates.at(-1), span = Math.max(1, days(from, to) + 1);
  const yearAgo = new Date(Date.parse(to) - 365 * DAY).toISOString().slice(0, 10);
  const value = (l) => l.quantity * l.unitPrice - l.discount;

  // orders: by invoice number, else date + customer (as the import does)
  const orders = new Map();
  for (const l of lines) {
    const ck = customerKey(l);
    const k = l.invoice ? `F-${l.invoice}` : `D-${l.date}-${ck ?? 'walkin'}`;
    const o = orders.get(k) ?? { date: l.date, customer: ck, name: l.customer, value: 0, skus: new Set() };
    o.value += value(l); o.skus.add(l.sku);
    orders.set(k, o);
  }
  const revenue = [...orders.values()].reduce((a, o) => a + o.value, 0);

  // customers: orders, spend, dates
  const cust = new Map();
  for (const o of orders.values()) {
    if (!o.customer) continue;
    const c = cust.get(o.customer) ?? { name: o.name, orders: 0, spend: 0, spendYear: 0, dates: [] };
    c.orders++; c.spend += o.value; c.dates.push(o.date);
    if (o.date > yearAgo) c.spendYear += o.value;
    cust.set(o.customer, c);
  }
  const identified = [...cust.values()].reduce((a, c) => a + c.spend, 0);
  const regulars = [...cust.values()].filter((c) => c.orders >= 2);
  const sortedSpend = [...cust.values()].map((c) => c.spend).sort((a, b) => b - a);
  const top = sortedSpend.slice(0, Math.max(1, Math.ceil(sortedSpend.length * 0.2))).reduce((a, v) => a + v, 0);

  // leaving: regulars later than 1.5x their usual interval (at least 30 days), not yet 4x
  const leaving = [];
  for (const c of regulars) {
    const ds = [...new Set(c.dates)].sort();
    if (ds.length < 2) continue;
    const usual = days(ds[0], ds.at(-1)) / (ds.length - 1);
    const since = days(ds.at(-1), to);
    if (usual > 0 && since > Math.max(30, 1.5 * usual) && since <= 4 * Math.max(usual, 30)) {
      leaving.push({ name: c.name, since, usual: Math.round(usual), spendYear: c.spendYear });
    }
  }
  leaving.sort((a, b) => b.spendYear - a.spendYear);

  // stopped selling: products sold before, not in the last 60 days (files of 120+ days)
  const stopped = [];
  if (span >= 120) {
    const cut = new Date(Date.parse(to) - 60 * DAY).toISOString().slice(0, 10);
    const prod = new Map();
    for (const l of lines) {
      const p = prod.get(l.sku) ?? { name: l.product, last: '', revenue: 0 };
      if (l.date > p.last) p.last = l.date;
      p.revenue += value(l);
      prod.set(l.sku, p);
    }
    for (const p of prod.values()) if (p.last < cut) stopped.push({ name: p.name, last: p.last, monthly: Math.round(p.revenue / (span / 30)) });
    stopped.sort((a, b) => b.monthly - a.monthly);
  }

  // the pair most often bought together (in at least 3 orders)
  const pairs = new Map(), names = new Map(lines.map((l) => [l.sku, l.product]));
  let multi = 0;
  for (const o of orders.values()) {
    const s = [...o.skus].sort();
    if (s.length < 2) continue;
    multi++;
    for (let i = 0; i < s.length; i++) for (let j = i + 1; j < s.length && j < i + 20; j++) {
      const k = `${s[i]}|${s[j]}`; pairs.set(k, (pairs.get(k) ?? 0) + 1);
    }
  }
  const bestPair = [...pairs.entries()].filter(([, n]) => n >= 3).sort((a, b) => b[1] - a[1])[0];

  // 0197: profit, from the lines that carry a purchase price — sales under cost (what they lost), the discounts given,
  // and the profit of the last 90 days (the store's usual quarter, the start of a goal) when nearly all lines have a cost
  const withCost = lines.filter((l) => l.cost !== null && l.cost > 0);
  const costRevenue = withCost.reduce((a, l) => a + value(l), 0);
  const costShare = revenue > 0 ? costRevenue / revenue : 0;
  const under = new Map();
  let profitSum = 0, underLines = 0, underLoss = 0;
  for (const l of withCost) {
    const p = value(l) - l.quantity * l.cost;
    profitSum += p;
    if (p < 0) {
      underLines++; underLoss -= p;
      const u = under.get(l.sku) ?? { name: l.product, loss: 0, lines: 0 };
      u.loss -= p; u.lines++;
      under.set(l.sku, u);
    }
  }
  const discountTotal = lines.reduce((a, l) => a + l.discount, 0);
  const from90 = new Date(Date.parse(to) - 89 * DAY).toISOString().slice(0, 10);
  const profit90 = span >= 90 && costShare >= 0.8
    ? Math.round(withCost.filter((l) => l.date >= from90).reduce((a, l) => a + value(l) - l.quantity * l.cost, 0)) : null;
  const profit = withCost.length ? {
    costShare, profit: Math.round(profitSum), margin: costRevenue > 0 ? profitSum / costRevenue : 0,
    under: { lines: underLines, loss: Math.round(underLoss), examples: [...under.values()].sort((a, b) => b.loss - a.loss).slice(0, 3).map((u) => ({ ...u, loss: Math.round(u.loss) })) },
    profit90,
  } : null;

  return {
    profit, discount: { total: Math.round(discountTotal), share: revenue + discountTotal > 0 ? discountTotal / (revenue + discountTotal) : 0 },
    from, to, days: span, orders: orders.size, revenue: Math.round(revenue), aov: Math.round(revenue / orders.size),
    customers: cust.size, identifiedShare: revenue > 0 ? identified / revenue : 0,
    regulars: regulars.length, regularShare: cust.size ? regulars.length / cust.size : 0,
    top20Share: identified > 0 ? top / identified : 0,
    leaving: { count: leaving.length, spendYear: Math.round(leaving.reduce((a, c) => a + c.spendYear, 0)), examples: leaving.slice(0, 5) },
    stopped: { count: stopped.length, monthly: stopped.reduce((a, p) => a + p.monthly, 0), examples: stopped.slice(0, 5) },
    pair: bestPair ? { a: names.get(bestPair[0].split('|')[0]), b: names.get(bestPair[0].split('|')[1]), orders: bestPair[1] } : null,
    multiShare: orders.size ? multi / orders.size : 0,
  };
}
