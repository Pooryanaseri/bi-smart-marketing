export { BOOK_FIELDS, BOOK_FIELD_FA } from './books-fields.mjs';
type Cols = { headerRow: number; map: Record<string, number>; headers: string[] };
export function detectBookColumns(rows: string[][], kind: 'purchase' | 'expense'): Cols;
export function guessKind(rows: string[][]): 'purchase' | 'expense';
export interface PurchaseDoc { supplier: string; reference: string | null; date: string; tax: number; key: string;
  items: { sku: string; name: string; quantity: number; unit_cost: number }[] }
export interface ExpenseDoc { date: string; title: string; amount: number; note: string | null; key: string }
export function toPurchases(rows: string[][], cols: Cols, o?: { unit?: 'rial' | 'toman'; from?: string | null }): { purchases: PurchaseDoc[]; skipped: Record<string, number> };
export function toExpenses(rows: string[][], cols: Cols, o?: { unit?: 'rial' | 'toman'; from?: string | null }): { expenses: ExpenseDoc[]; skipped: Record<string, number> };
export function expenseAccountFor(title: string, accounts: string[]): string;
