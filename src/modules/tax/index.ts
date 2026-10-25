import type { PoolClient } from 'pg';
import { jalaliMonthRange } from '@/lib/jalali.mjs';

/** Tax readiness for Moadian filings (0118): the store's tax identity, product ids, and the period's invoice lines. */
export interface TaxProfile { economic_code: string | null; national_id: string | null; memory_id: string | null; vat_rate: number }
export interface TaxLine {
  invoice_id: string; order_number: string; purchased_at: string; buyer_type: 1 | 2; buyer_tax_id: string | null; buyer_name: string | null;
  product_name: string; sstid: string | null; quantity: number; unit_price: number; line_discount: number; line_net: number;
  vat_rate: number | null; invoice_tax_recorded: number; invoice_total: number; missing: string[];
}

export async function getTaxProfile(db: PoolClient): Promise<TaxProfile | null> {
  return (await db.query('SELECT economic_code, national_id, memory_id, vat_rate::float8 AS vat_rate FROM public.seller_tax_profiles')).rows[0] ?? null;
}
export async function setTaxProfile(db: PoolClient, p: Partial<TaxProfile>) {
  await db.query('SELECT public.set_tax_profile($1)', [JSON.stringify(p)]);
}
export async function setProductTax(db: PoolClient, id: string, sstid: string | null, vat: number | null) {
  await db.query('SELECT public.set_product_tax($1, $2, $3)', [id, sstid, vat]);
}
export async function setCustomerTaxId(db: PoolClient, id: string, taxId: string | null) {
  await db.query('SELECT public.set_customer_tax_id($1, $2)', [id, taxId]);
}
export async function getTaxLines(db: PoolClient, from: string, to: string): Promise<TaxLine[]> {
  return (await db.query(`SELECT invoice_id, order_number, purchased_at::text, buyer_type, buyer_tax_id, buyer_name, product_name, sstid, quantity,
      unit_price::float8 AS unit_price, line_discount::float8 AS line_discount, line_net::float8 AS line_net, vat_rate::float8 AS vat_rate,
      invoice_tax_recorded::float8 AS invoice_tax_recorded, invoice_total::float8 AS invoice_total, missing
    FROM public.tax_invoice_lines($1, $2)`, [from, to])).rows;
}
/** Products sold in the period without a goods/service id: what to fill before filing. */
export async function productsMissingSstid(db: PoolClient, from: string, to: string) {
  return (await db.query(`SELECT p.id, p.name, p.sku, p.vat_rate::float8 AS vat_rate, count(*)::int AS lines
    FROM public.v_valid_invoices v JOIN public.invoice_items ii ON ii.invoice_id = v.id JOIN public.products p ON p.id = ii.product_id
    WHERE p.tax_sstid IS NULL AND v.purchased_at >= app.day_start($1::date) AND v.purchased_at < app.day_start($2::date + 1)
    GROUP BY p.id ORDER BY count(*) DESC, p.name LIMIT 200`, [from, to])).rows as { id: string; name: string; sku: string; vat_rate: number | null; lines: number }[];
}

/** A Jalali month → ISO dates [from, to]; defaults to the current Tehran month. */
export const monthRange = (y?: number, m?: number) => jalaliMonthRange(y ?? 0, m ?? 0);
