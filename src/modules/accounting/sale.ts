import type { PoolClient } from 'pg';
import { toLatinDigits } from '../../lib/digits.mjs';

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
function amount(value: unknown) {
  const digits = toLatinDigits(String(value ?? '')).replace(/[,،٬\s]/g, '');
  if (!/^\d+$/.test(digits) || !Number.isSafeInteger(Number(digits))) {
    throw Error('تعداد یا مبلغ یکی از ردیف‌های فاکتور معتبر نیست.');
  }
  return Number(digits);
}

// Refuse the whole receipt on a bad line. Never post a truncated invoice.
export function saleLines(input: unknown, books = false) {
  const max = books ? 100 : 50;
  if (!Array.isArray(input) || !input.length || input.length > max)
    throw Error('تعداد ردیف‌های فاکتور باید بین یک و ' + max.toLocaleString('fa-IR') + ' باشد.');
  return input.map((line) => {
    const quantity = amount(line?.quantity);
    if (!quantity || !uuid.test(String(line?.product_id))) throw Error('کالا یا تعداد معتبر نیست.');
    return {
      product_id: String(line.product_id),
      quantity,
      unit_price: amount(line.unit_price),
      ...(books ? { discount_amount: amount(line.discount_amount ?? 0) } : {}),
    };
  });
}

// Keep payment splitting in acc_sale and device verification in pos_sale.
export async function submitSale(
  db: PoolClient,
  sale: Record<string, unknown>,
  route: { type: 'books' } | { type: 'counter'; station: string } | { type: 'quick' },
) {
  const data = JSON.stringify(sale);
  if (route.type === 'counter')
    return (await db.query('SELECT public.pos_sale($1,$2) AS r', [route.station, data])).rows[0].r;
  if (route.type === 'books')
    return (await db.query('SELECT public.acc_sale($1::jsonb) AS r', [data])).rows[0].r;
  if (sale.birthday_token)
    return (await db.query('SELECT public.birthday_sale($1,$2) AS r', [data, sale.birthday_token])).rows[0].r;
  return (await db.query('SELECT public.quick_sale($1) AS r', [data])).rows[0].r;
}
