import { Fragment } from 'react';
import Link from 'next/link';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { getInvoiceView } from '@/modules/accounting';
import { invoiceHeaderAction } from '../../../actions';
import { displayIdentifier } from '@/lib/local-auth.mjs';
import { PrintButton } from './print-button';

export const dynamic = 'force-dynamic';

/** A sale invoice of the books, laid out for printing (A5 or a receipt printer) or saving as PDF from the browser. */
const SIZES = { a5: { label: 'A5', page: 'A5', margin: '8mm' }, a4: { label: 'A4', page: 'A4', margin: '12mm' }, receipt: { label: 'فیش ۸۰ میلی‌متری', page: '80mm 200mm', margin: '3mm' } } as const;
type Size = keyof typeof SIZES;
interface Header { name: string; address: string | null; postal_code: string | null; phone: string | null; economic_code: string | null; national_id: string | null }

export default async function InvoicePrintPage({ params, searchParams }: { params: Promise<{ id: string }>; searchParams: Promise<{ size?: string }> }) {
  await getSessionClaims('/tax');
  const claims = await getSessionClaims('/accounting');
  if (!claims) redirect('/');
  const { id } = await params;
  if (!/^[0-9a-f-]{36}$/i.test(id)) notFound();
  const asked = (await searchParams).size;
  const size: Size = asked === 'a4' || asked === 'receipt' ? asked : 'a5';
  const { v, h, buyerTaxId } = await withTenant(claims, async (db) => {
    const v = await getInvoiceView(db, id);
    const h: Header = (await db.query('SELECT public.invoice_header() AS h')).rows[0].h;
    const buyerTaxId: string | null = (await db.query('SELECT c.tax_id FROM public.invoices i JOIN public.customers c ON c.id = i.customer_id WHERE i.id = $1', [id])).rows[0]?.tax_id ?? null;
    return { v, h, buyerTaxId };
  });
  if (!v) notFound();
  const owner = claims.seller_role === 'owner';
  const i = v.invoice;
  const paid = v.payments.reduce((t, p) => t + Number(p.amount), 0);
  const anyDisc = v.items.some((it) => Number(it.discount_amount) > 0);
  return (
    <main className={`shell invoice-print size-${size}`}>
      {/* the paper the owner picked; the browser's print dialog uses it */}
      <style>{`@media print { @page { size: ${SIZES[size].page}; margin: ${SIZES[size].margin}; } }`}</style>
      <div className="topbar no-print">
        <Link href="/accounting?tab=sale" className="btn">بازگشت</Link>
        <div className="inline-form">
          {(Object.keys(SIZES) as Size[]).map((k) => (
            <Link key={k} href={`/accounting/invoices/${id}?size=${k}`} className={`btn${k === size ? ' btn-primary' : ''}`} aria-current={k === size ? 'page' : undefined}>{SIZES[k].label}</Link>
          ))}
          <PrintButton />
        </div>
      </div>
      <article className="card"><div className="card-body">
        <header className="invoice-head">
          <div>
            <h1>{h.name ?? v.seller}</h1>
            <div className="muted">فاکتور فروش</div>
            {h.address && <div className="invoice-small">{h.address}{h.postal_code && <> · کد پستی <span dir="ltr">{h.postal_code}</span></>}</div>}
            {h.phone && <div className="invoice-small">تلفن: <span dir="ltr">{h.phone}</span></div>}
            {(h.economic_code || h.national_id) && (
              <div className="invoice-small">
                {h.economic_code && <>کد اقتصادی: <span dir="ltr">{h.economic_code}</span></>}
                {h.economic_code && h.national_id && ' · '}
                {h.national_id && <>شناسه ملی: <span dir="ltr">{h.national_id}</span></>}
              </div>
            )}
          </div>
          <div className="invoice-meta">
            <div>شماره: <span dir="ltr">{i.order_number}</span></div>
            <div>تاریخ: {faDate(i.purchased_at)}</div>
            {i.status !== 'completed' && <div className="danger-text">{i.status === 'returned' ? 'مرجوع شده' : 'باطل شده'}</div>}
          </div>
        </header>
        {v.customer && <p>مشتری: {v.customer.name}{v.customer.phone && <> · <span dir="ltr">{displayIdentifier(v.customer.phone)}</span></>}{buyerTaxId && <> · کد ملی/اقتصادی: <span dir="ltr">{buyerTaxId}</span></>}</p>}
        <table className="invoice-items">
          <thead><tr><th>کالا</th><th className="num">تعداد</th><th className="num">قیمت واحد</th>{anyDisc && <th className="num">تخفیف</th>}<th className="num">مبلغ</th></tr></thead>
          <tbody>
            {v.items.map((it, k) => (
              <tr key={k}><td>{it.name}</td><td className="num">{faInt(it.quantity)}</td><td className="num">{faInt(it.unit_price)}</td>
                {anyDisc && <td className="num">{Number(it.discount_amount) ? faInt(it.discount_amount) : ''}</td>}<td className="num">{faInt(it.amount)}</td></tr>
            ))}
          </tbody>
        </table>
        <dl className="invoice-sum">
          <dt>جمع کالا</dt><dd>{faInt(Number(i.subtotal) - Number(i.discount_amount))}</dd>
          {Number(i.shipping_cost) > 0 && <><dt>هزینه ارسال</dt><dd>{faInt(i.shipping_cost)}</dd></>}
          {Number(i.tax_amount) > 0 && <><dt>مالیات بر ارزش افزوده</dt><dd>{faInt(i.tax_amount)}</dd></>}
          <dt><b>مبلغ قابل پرداخت</b></dt><dd><b>{faInt(i.total_amount)} تومان</b></dd>
          {v.payments.map((p, k) => <Fragment key={k}><dt>پرداخت ({p.account})</dt><dd>{faInt(p.amount)}</dd></Fragment>)}
          {Number(v.due) > 0 && <><dt>مانده (نسیه)</dt><dd>{faInt(v.due)}</dd></>}
        </dl>
        {paid === 0 && Number(v.due) === 0 && <p className="muted">بدون مبلغ</p>}
        <p className="muted">این فاکتور یک سند داخلی فروشگاه است و جایگزین صورتحساب الکترونیکی سامانه مؤدیان نیست.</p>
      </div></article>
      {owner && (
        <details className="card no-print" style={{ marginBlockStart: 16 }}>
          <summary className="card-body"><strong>سربرگ فاکتور</strong> <span className="muted">(نشانی، کد پستی و تلفن فروشگاه؛ کد اقتصادی از صفحه سامانه مودیان)</span></summary>
          <form action={invoiceHeaderAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="back" value={`/accounting/invoices/${id}?size=${size}`} />
            <label>نشانی<input name="address" defaultValue={h.address ?? ''} maxLength={300} /></label>
            <label>کد پستی (۱۰ رقم)<input name="postal_code" defaultValue={h.postal_code ?? ''} inputMode="numeric" maxLength={10} dir="ltr" /></label>
            <label>تلفن<input name="phone" defaultValue={h.phone ?? ''} inputMode="tel" maxLength={20} dir="ltr" /></label>
            <button type="submit" className="btn btn-primary">ذخیره سربرگ</button>
          </form>
        </details>
      )}
    </main>
  );
}
