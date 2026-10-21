import { Fragment } from 'react';
import Link from 'next/link';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { getInvoiceView } from '@/modules/accounting';
import { PrintButton } from './print-button';

export const dynamic = 'force-dynamic';

/** A sale invoice of the books, laid out for printing (A5 or a receipt printer) or saving as PDF from the browser. */
export default async function InvoicePrintPage({ params }: { params: Promise<{ id: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const { id } = await params;
  if (!/^[0-9a-f-]{36}$/i.test(id)) notFound();
  const v = await withTenant(claims, (db) => getInvoiceView(db, id));
  if (!v) notFound();
  const i = v.invoice;
  const paid = v.payments.reduce((t, p) => t + Number(p.amount), 0);
  const anyDisc = v.items.some((it) => Number(it.discount_amount) > 0);
  return (
    <main className="shell invoice-print">
      <div className="topbar no-print">
        <Link href="/accounting?tab=sale" className="btn">بازگشت</Link>
        <PrintButton />
      </div>
      <article className="card"><div className="card-body">
        <header className="invoice-head">
          <div><h1>{v.seller}</h1><div className="muted">فاکتور فروش</div></div>
          <div className="invoice-meta">
            <div>شماره: <span dir="ltr">{i.order_number}</span></div>
            <div>تاریخ: {faDate(i.purchased_at)}</div>
            {i.status !== 'completed' && <div className="danger-text">{i.status === 'returned' ? 'مرجوع شده' : 'باطل شده'}</div>}
          </div>
        </header>
        {v.customer && <p>مشتری: {v.customer.name}{v.customer.phone && <span dir="ltr"> {v.customer.phone}</span>}</p>}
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
    </main>
  );
}
