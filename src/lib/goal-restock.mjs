// Independent alternatives for the next order. Assume constant unit demand,
// one delivery after the stated lead time and sales at the current list price.
function sellableUnits(weekly, lead, days, onHand) {
  const stockAtDelivery = Math.max(0, onHand - weekly * lead / 7);
  return Math.max(0, Math.floor(weekly * days / 7 - stockAtDelivery));
}

function restockCandidates(lines, cash, gap, daysLeft) {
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
    const uncovered = sellableUnits(weekly, lead, days, line.on_hand);
    const units = Math.floor(Math.min(uncovered, line.need_qty, Math.round(cash*100) / Math.round(cost*100)));
    if (units < 1) continue;
    const revenue = units * price;
    alternatives.push({id:line.product_id,name:line.product_name,units,unitCost:cost,unitPrice:price,cost:units*cost,revenue,
      gross:units*(price-cost),coverage:Math.min(gap,revenue),days,lead,source:line.demand_source});
  }
  return alternatives.sort((a,b)=>b.coverage-a.coverage || b.gross-a.gross || a.cost-b.cost || a.id.localeCompare(b.id));
}

export function restockPlan(lines, cash, gap, daysLeft) {
  const candidates = restockCandidates(lines,cash,gap,daysLeft);
  const alternatives = candidates.slice(0,3);
  if (!candidates.length) return {alternatives,basket:null};

  // PostgreSQL prices carry two decimal places. Track the shared cash in
  // integer hundredths so the final affordable unit is handled consistently.
  const budget = Math.round(cash*100), target = Math.round(gap*100);
  const items = candidates.map(c=>({id:c.id,name:c.name,max:c.units,
    buy:Math.round(c.unitCost*100),sell:Math.round(c.unitPrice*100)}));
  let best = {cost:0,revenue:0,gross:0,coverage:0,items:[]};
  const picks = [];
  function consider(cost,revenue) {
    const gross = revenue-cost, coverage = Math.min(target,revenue);
    if (coverage < best.coverage || (coverage === best.coverage &&
        (gross < best.gross || (gross === best.gross && cost >= best.cost)))) return;
    best = {cost,revenue,gross,coverage,items:picks.slice()};
  }

  let combinations = 1;
  for (const item of items) {
    combinations *= item.max+1;
    if (combinations>30000) break;
  }
  const exact = combinations <= 30000;
  if (exact) {
    function visit(index,cost,revenue) {
      if (index === items.length) { consider(cost,revenue); return; }
      const item = items[index];
      visit(index+1,cost,revenue);
      const max = Math.min(item.max,Math.floor((budget-cost)/item.buy));
      for (let units=1;units<=max;units++) {
        picks.push({id:item.id,name:item.name,units});
        visit(index+1,cost+units*item.buy,revenue+units*item.sell);
        picks.pop();
      }
    }
    visit(0,0,0);
  } else {
    // The first pass starts with the best standalone order and can spend its
    // leftover cash. The second prioritises projected return per toman.
    for (const order of [items,[...items].sort((a,b)=>b.sell/b.buy-a.sell/a.buy)]) {
      let cost=0, revenue=0;
      picks.length=0;
      for (const item of order) {
        const units = Math.min(item.max,Math.floor((budget-cost)/item.buy));
        if (!units) continue;
        picks.push({id:item.id,name:item.name,units});
        cost+=units*item.buy;
        revenue+=units*item.sell;
      }
      consider(cost,revenue);
    }
  }
  // Stress the chosen order, keeping its quantities, prices and delivery dates fixed.
  const selected = new Map(best.items.map(item => [item.id, item.units]));
  const demandDropPercent = 25;
  let soldCost = 0, sales = 0;
  for (const line of lines) {
    const ordered = selected.get(line.product_id);
    if (!ordered) continue;
    const {lead_days:lead, cover_days:cover} = line.evidence;
    const weekly = line.weekly_demand * (1 - demandDropPercent / 100);
    const sold = Math.min(ordered, sellableUnits(weekly, lead, Math.min(daysLeft - lead, cover), line.on_hand));
    soldCost += sold * Math.round(line.unit_cost * 100);
    sales += sold * Math.round(line.sale_price * 100);
  }
  const downside = {demandDropPercent, revenue:sales/100, gross:(sales-soldCost)/100,
    coverage:Math.min(target,sales)/100, unsoldCost:(best.cost-soldCost)/100};
  const basket = {downside,items:best.items,exact,cost:best.cost/100,revenue:best.revenue/100,
    gross:best.gross/100,coverage:best.coverage/100,remaining:(budget-best.cost)/100};
  return {alternatives,basket};
}
