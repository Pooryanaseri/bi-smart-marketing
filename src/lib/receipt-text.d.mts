export interface ReceiptDraft {
  items: { product_id: string; name: string; qty: number; price: number; price_from_list: boolean }[];
  total: number | null; discount: number; phone: string | null; pay: 'cash' | 'pos' | 'bank' | 'credit' | null;
  unmatched: string[]; rial: boolean; matches: boolean;
}
export function parseReceiptText(text: string, products: { id: string; name: string; sale_price: number }[]): ReceiptDraft;
export function visualToLogical(line: string): string;
export function parseReceiptBest(text: string, products: { id: string; name: string; sale_price: number }[]): ReceiptDraft & { visual: boolean };
