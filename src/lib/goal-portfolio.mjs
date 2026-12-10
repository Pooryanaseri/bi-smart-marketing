export function choosePortfolio(offers, { gap, capacity, budget, minMargin }) {
  // Both lists use the same total ordering. Every customer in the top 12
  // offers also appears among the top 12 distinct customers.
  if (offers.length > 24 || (offers.length > 16 && new Set(offers.map(o => o.customer)).size > 12)) {
    throw new RangeError('portfolio shortlist exceeds its customer or offer limit');
  }
  const empty = { ids: [], revenue: 0, profit: 0, cost: 0 };
  let best = empty;
  const customers = new Set(), units = new Map(), ids = [];
  function visit(index, revenue, profit, cost) {
    const score = Math.min(gap, revenue), prior = Math.min(gap, best.revenue);
    if (score > prior || (score === prior && (profit > best.profit || (profit === best.profit && cost < best.cost)))) {
      best = { ids: [...ids], revenue, profit, cost };
    }
    if (ids.length >= capacity) return;
    for (let i = index; i < offers.length; i++) {
      const o = offers[i];
      if (!o.customer || customers.has(o.customer) || !(o.revenue > 0 && o.profit > 0 && o.cost >= 0)
        || 100 * o.profit < minMargin * o.revenue || cost + o.cost > budget) continue;
      const used = units.get(o.product) ?? 0;
      if (o.product && used + 1 > o.stock) continue;
      ids.push(o.id);
      customers.add(o.customer);
      if (o.product) units.set(o.product, used + 1);
      visit(i + 1, revenue + o.revenue, profit + o.profit, cost + o.cost);
      ids.pop();
      customers.delete(o.customer);
      if (o.product) units.set(o.product, used);
    }
  }
  visit(0, 0, 0, 0);
  return best;
}
