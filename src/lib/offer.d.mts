export interface OfferInput {
  anchor: { id: string; name: string; price: number };
  companion: { id: string; name: string; price: number; discountPct: number; unitProfit: number; dead: boolean };
  bonus?: { id: string; name: string; price: number; cost: number } | null; guaranteeDays?: number | null; store: string;
}
export interface Offer {
  ok: boolean; price: number; full: number; extraProfit: number; bonus: { id: string; name: string; price: number; cost: number } | null;
  bonusDropped: boolean; discountPct: number; text: string; why: string[];
}
export function buildOffer(o: OfferInput): Offer;
export function pickBonus<T extends { id: string; price: number; cost: number; onHand: number | null }>(products: T[], exclude: string[], maxCost: number): T | null;
export interface WeekFacts {
  store: string; bestseller?: { name: string; buyers: number } | null; newArrivals?: string[]; offerText?: string | null; quote?: string | null;
  occasion?: { title: string; date: string; daysAway: number } | null; giftText?: string | null; favourite?: { category: string; buyers: number } | null;
}
export function buildWeekPlan(f: WeekFacts): { day: string; title: string; why: string; text: string }[];
