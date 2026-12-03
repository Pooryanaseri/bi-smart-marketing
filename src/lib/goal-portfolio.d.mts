export interface PortfolioOffer {id:string; title:string; customer:string; product:string|null; stock:number; cost:number; revenue:number; profit:number}
export function choosePortfolio(offers: PortfolioOffer[], limits: {gap:number; capacity:number; budget:number; minMargin:number}):
 {ids:string[]; revenue:number; profit:number; cost:number};
