export const WHATIF_LEVERS: Record<'price' | 'newBuyers' | 'repeat' | 'basket' | 'discount', { label: string; unit: string; max: number }>;
export type WhatIfKey = keyof typeof WHATIF_LEVERS;
export interface WhatIfBase {
  revenue: number | string; net_profit: number | string; orders: number | string; margin: number | string | null; buyers?: number | string;
  new_buyers?: number | string; first_order_profit: number | string | null; returning_profit: number | string; hand_discount: number | string;
}
export interface WhatIfTerm { label: string; value: number; kind: 'toman' | 'pct' | 'count' }
export interface WhatIfLever { key: WhatIfKey; gain: number; assumption: string; terms: WhatIfTerm[]; breakEvenDrop?: number | null }
export function whatIf(base: WhatIfBase, input: Partial<Record<WhatIfKey, number>>, goal?: number | null): {
  input: Record<WhatIfKey, number>; levers: WhatIfLever[]; added: number; baseline: number; month: number; growthPct: number | null;
  goal: number | null; goalPct: number | null; gap: number | null;
};
