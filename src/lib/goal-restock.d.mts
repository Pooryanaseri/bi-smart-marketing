import type { BuyLine } from '../modules/forecast';
export function restockAlternatives(lines: (BuyLine & {sale_price:number|null})[], cash:number, gap:number, daysLeft:number): {
  id:string; name:string; units:number; cost:number; revenue:number; gross:number; coverage:number;
  days:number; lead:number; source:BuyLine['demand_source'];
}[];
