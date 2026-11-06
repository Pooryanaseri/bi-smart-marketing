export interface Kit {
  label: string; icon: string; hint: string; group: string; cycle: string; inventory: boolean; seasonal: boolean;
  customerType: 'consumer' | 'business' | 'both'; channels: string[];
  items?: string; customers?: string; featured: string[]; fold?: string[]; categories: string[];
  tips: { text: string; href: string }[]; note?: string;
}
export const INDUSTRY_GROUPS: string[];
export const KITS: Record<string, Kit>;
export function kitOf(key: string | null | undefined): Kit | null;
export function industryOptions(): { group: string; options: { value: string; label: string; icon: string; hint: string }[] }[];
export function vocabOf(key: string | null | undefined): { items: string; customers: string };
export function starterProfile(key: string): {
  industry_key: string; purchase_cycle: string; sales_channels: string[]; customer_type: string;
  has_inventory: boolean; seasonal: boolean; avg_ticket: null;
} | null;
export function suggestedCategories(key: string | null | undefined, existing: string[]): string[];
