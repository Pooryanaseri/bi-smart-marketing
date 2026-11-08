export function normalize(s: string): string;
export function parseVoiceSale(text: string, products: { id: string; name: string; sale_price: number }[]): {
  items: { product_id: string; name: string; qty: number; price: number }[];
  pay: 'cash' | 'pos' | 'bank' | 'credit' | null; phone: string | null; unmatched: string[];
};
export function bestProduct<P extends { name: string }>(words: string[], products: P[]): P | null;
