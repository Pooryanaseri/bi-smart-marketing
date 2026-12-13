import { NextResponse, type NextRequest } from 'next/server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { getJournal, getPartyBalances, getTrialBalance } from '@/modules/accounting';

export const dynamic = 'force-dynamic';

const DATE = /^\d{4}-\d{2}-\d{2}$/;
// a cell that starts like a formula is quoted so a spreadsheet shows it as text (CSV injection)
const cell = (v: unknown) => {
  let s = v === null || v === undefined ? '' : String(v);
  if (/^[=+\-@\t\r]/.test(s) && Number.isNaN(Number(s))) s = `'${s}`;
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
};
const csv = (head: string[], rows: unknown[][]) => `﻿${[head, ...rows].map((r) => r.map(cell).join(',')).join('\r\n')}\r\n`;

/** GET /api/accounting/export?kind=journal|trial|parties&from=&to= — the owner's books as CSV for the accountant (Excel opens it). */
export async function GET(req: NextRequest) {
  await getSessionClaims('export');
  const claims = await getSessionClaims('accounting');
  if (!claims) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  if (claims.seller_role !== 'owner') return NextResponse.json({ error: 'forbidden' }, { status: 403 });
  const u = req.nextUrl.searchParams;
  const kind = u.get('kind');
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  const from = DATE.test(u.get('from') ?? '') ? u.get('from')! : `${today.slice(0, 4)}-01-01`;
  const to = DATE.test(u.get('to') ?? '') ? u.get('to')! : today;
  let body: string;
  if (kind === 'journal') {
    const rows = await withTenant(claims, (db) => getJournal(db, from, to));
    body = csv(['شماره سند', 'تاریخ', 'نوع', 'شرح', 'ردیف', 'کد حساب', 'نام حساب', 'بدهکار', 'بستانکار', 'طرف حساب', 'برگشت سند'],
      rows.map((r) => [r.entry_no, r.entry_date, r.kind, r.description, r.line_no, r.account_code, r.account_name, r.debit, r.credit, r.party, r.reverses_no]));
  } else if (kind === 'trial') {
    const rows = await withTenant(claims, (db) => getTrialBalance(db, to));
    body = csv(['کد حساب', 'نام حساب', 'نوع', 'گردش بدهکار', 'گردش بستانکار', 'مانده'], rows.map((r) => [r.code, r.name, r.type, r.debit, r.credit, r.balance]));
  } else if (kind === 'parties') {
    const rows = await withTenant(claims, (db) => getPartyBalances(db));
    body = csv(['نوع', 'نام', 'تلفن', 'مانده', 'آخرین سند'], rows.map((r) => [r.party === 'customer' ? 'مشتری' : 'تأمین‌کننده', r.name, r.phone, r.balance, r.last_entry]));
  } else {
    return NextResponse.json({ error: 'kind = journal | trial | parties' }, { status: 400 });
  }
  return new NextResponse(body, { headers: {
    'content-type': 'text/csv; charset=utf-8', 'cache-control': 'no-store',
    'content-disposition': `attachment; filename="${kind}-${to}.csv"`,
  } });
}
