import { NextResponse, type NextRequest } from 'next/server';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { isoToJalali } from '@/lib/jalali.mjs';
import { getTaxLines, getTaxProfile } from '@/modules/tax';

export const dynamic = 'force-dynamic';

const DATE = /^\d{4}-\d{2}-\d{2}$/;
const cell = (v: unknown) => {
  let s = v === null || v === undefined ? '' : String(v);
  if (/^[=+\-@\t\r]/.test(s) && Number.isNaN(Number(s))) s = `'${s}`;
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
};
const tehranDate = (ts: string) => {
  const d = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date(ts));
  const j = isoToJalali(d);
  return `${j.jy}/${String(j.jm).padStart(2, '0')}/${String(j.jd).padStart(2, '0')}`;
};

/**
 * GET /api/tax/export?from=&to= — the period's valid invoice lines with what a Moadian filing needs (0118), as CSV
 * for the store's accountant or trusted provider. The owner or the store's supporter (0188). Not the tax system's own upload format.
 */
export async function GET(req: NextRequest) {
  await getSessionClaims('export');
  const claims = await getSessionClaims('tax');
  if (!claims) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  if (!seesOwnerViews(claims)) return NextResponse.json({ error: 'forbidden' }, { status: 403 });   // 0188: the supporter too
  const from = req.nextUrl.searchParams.get('from') ?? '', to = req.nextUrl.searchParams.get('to') ?? '';
  if (!DATE.test(from) || !DATE.test(to)) return NextResponse.json({ error: 'from and to (YYYY-MM-DD) are required' }, { status: 400 });
  const { profile, lines } = await withTenant(claims, async (db) => ({ profile: await getTaxProfile(db), lines: await getTaxLines(db, from, to) }));
  const head = ['شماره فاکتور', 'تاریخ (شمسی)', 'نوع صورتحساب', 'کد ملی/اقتصادی خریدار', 'نام خریدار', 'شرح کالا', 'شناسه کالا/خدمت', 'تعداد',
    'مبلغ واحد (تومان)', 'تخفیف ردیف (تومان)', 'مبلغ پس از تخفیف (تومان)', 'نرخ ارزش افزوده (%)', 'مالیات ثبت‌شده فاکتور (تومان)', 'جمع فاکتور (تومان)', 'ناقص',
    'کد اقتصادی فروشنده', 'شناسه حافظه مالیاتی'];
  const rows = lines.map((l) => [l.order_number, tehranDate(l.purchased_at), l.buyer_type === 1 ? 'نوع اول' : 'نوع دوم', l.buyer_tax_id, l.buyer_name,
    l.product_name, l.sstid, l.quantity, l.unit_price, l.line_discount, l.line_net, l.vat_rate, l.invoice_tax_recorded, l.invoice_total,
    l.missing.map((m) => (m === 'sstid' ? 'شناسه کالا' : 'نرخ مالیات')).join(' و '), profile?.economic_code, profile?.memory_id]);
  const body = `﻿${[head, ...rows].map((r) => r.map(cell).join(',')).join('\r\n')}\r\n`;
  return new NextResponse(body, { headers: {
    'content-type': 'text/csv; charset=utf-8', 'cache-control': 'no-store',
    'content-disposition': `attachment; filename="moadian-${from}-${to}.csv"`,
  } });
}
