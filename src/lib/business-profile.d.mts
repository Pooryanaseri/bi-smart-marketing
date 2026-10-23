export interface BusinessProfile {
  industry_key: string; sales_channels: string[]; purchase_cycle: string; customer_type: string;
  avg_ticket: number | null; has_inventory: boolean; seasonal: boolean;
}
export const INDUSTRIES: Record<string, string>;
export const CHANNELS: Record<string, string>;
export const CYCLES: Record<string, string>;
export const CUSTOMER_TYPES: Record<string, string>;
export const DEFAULT_CYCLE: Record<string, string>;
export const SETTING_LABELS: Record<string, string>;
export const SETTING_DEFAULTS: Record<string, number>;
export function foldedPages(p: Pick<BusinessProfile, 'industry_key' | 'sales_channels' | 'purchase_cycle' | 'customer_type' | 'seasonal'> | null): { href: string; label: string; why: string }[];
export function parseProfileForm(get: (name: string) => string | null, getAll: (name: string) => string[]):
  { error: string; profile?: undefined } | { profile: BusinessProfile; error?: undefined };
