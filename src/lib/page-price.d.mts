export function extractPagePrice(html: string): { price: number; currency: string | null; availability: 'in_stock' | 'out_of_stock' | 'unknown'; via: 'json-ld' | 'meta' } | null;
export function toToman(price: number, pageCurrency: string | null, configured?: string): number;
