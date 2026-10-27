export type SalesField = 'date' | 'invoice' | 'customer' | 'customer_code' | 'phone' | 'product' | 'sku' | 'quantity' | 'unit_price' | 'line_total' | 'discount' | 'cost' | 'category';
export const FIELDS: SalesField[];
export const FIELD_FA: Record<SalesField, string>;
export interface Columns { headerRow: number; map: Partial<Record<SalesField, number>>; headers: string[] }
export function detectColumns(rows: string[][]): Columns;
export function parseNumber(v: unknown): number | null;
export function parseDate(v: unknown): string | null;
export interface SaleLine {
  date: string; invoice: string | null; customer: string | null; customerCode: string | null; phone: string | null; sku: string; product: string;
  quantity: number; unitPrice: number; discount: number; cost: number | null; category: string | null;
}
export interface Skipped { no_date: number; no_product: number; no_amount: number; returns: number; totals: number }
export function toLines(rows: string[][], cols: { headerRow: number; map: Partial<Record<SalesField, number>> }, o?: { unit?: 'rial' | 'toman' }): { lines: SaleLine[]; skipped: Skipped };
export function customerKey(l: SaleLine): string | null;
export function toImports(lines: SaleLine[], o?: { marginPct?: number }): {
  products: Record<string, unknown>[]; customers: Record<string, unknown>[]; invoices: (Record<string, unknown> & { items: unknown[] })[]; estimatedCost: number;
};
