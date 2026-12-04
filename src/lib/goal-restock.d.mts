import type { BuyLine } from '../modules/forecast';
interface Alternative {
  id:string; name:string; units:number; cost:number; revenue:number; gross:number; coverage:number;
  days:number; lead:number; source:BuyLine['demand_source'];
}

export function restockPlan(lines: (BuyLine & {sale_price:number|null})[], cash:number, gap:number, daysLeft:number): {
  alternatives:Alternative[];
  basket:null | {downside:{demandDropPercent:number;revenue:number;gross:number;coverage:number;unsoldCost:number};
    items:{id:string;name:string;units:number}[];exact:boolean;cost:number;revenue:number;gross:number;coverage:number;remaining:number};
};
