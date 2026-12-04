// Independent alternatives for the next order. Assume constant unit demand,
// one delivery after the stated lead time and sales at the current list price.
export function restockAlternatives(lines, cash, gap, daysLeft) {
  if (!Number.isFinite(cash) || cash <= 0 || !Number.isFinite(gap) || gap < 0 ||
      !Number.isInteger(daysLeft) || daysLeft <= 0) return [];
  const alternatives = [];
  for (const line of lines) {
    const {unit_cost:cost, sale_price:price, weekly_demand:weekly, evidence} = line;
    const lead = evidence.lead_days, cover = evidence.cover_days;
    if (![cost,price,weekly,lead,cover,line.on_hand,line.need_qty].every(Number.isFinite) ||
        cost <= 0 || price <= cost || weekly <= 0 || lead < 0 || cover <= 0 || line.need_qty < 1) continue;
    const days = Math.min(daysLeft - lead, cover);
    if (days <= 0) continue;
    const stockAtDelivery = Math.max(0, line.on_hand - weekly * lead / 7);
    const uncovered = Math.max(0, weekly * days / 7 - stockAtDelivery);
    const units = Math.floor(Math.min(uncovered, line.need_qty, cash / cost));
    if (units < 1) continue;
    const revenue = units * price;
    alternatives.push({id:line.product_id,name:line.product_name,units,cost:units*cost,revenue,
      gross:units*(price-cost),coverage:Math.min(gap,revenue),days,lead,source:line.demand_source});
  }
  return alternatives.sort((a,b)=>b.coverage-a.coverage || b.gross-a.gross || a.cost-b.cost || a.id.localeCompare(b.id)).slice(0,3);
}
