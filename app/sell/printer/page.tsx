import Link from 'next/link';
import { headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import { listPendingReceipts, listPrinterAgents } from '@/modules/printer';
import { PAY_FA } from '@/lib/bale-sale.mjs';
import { ignorePrintedAction, recordMatchingPrintedAction, recordPrintedAction, revokePrinterAgentAction } from './actions';
import { NewPrinterAgent } from './new-agent';

export const dynamic = 'force-dynamic';

const time = (iso: string) => new Intl.DateTimeFormat('fa-IR', { timeZone: 'Asia/Tehran', hour: '2-digit', minute: '2-digit' }).format(new Date(iso));

/** «رسیدهای چاپگر» (0164): receipts the shop's own software printed, waiting for one tap each. */
export default async function PrinterReceiptsPage({ searchParams }: { searchParams: Promise<{ ok?: string; all?: string; failed?: string }> }) {
  const claims = await getSessionClaims('/sell');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const q = await searchParams;
  const on = process.env.PRINTER_AGENT_ENABLED === 'true';
  const d = await withTenant(claims, async (db) => ({ ...(await listPendingReceipts(db)), agents: owner ? await listPrinterAgents(db) : [] }));
  const h = await headers();
  const appUrl = (process.env.APP_BASE_URL ?? `https://${h.get('x-forwarded-host') ?? h.get('host') ?? ''}`).replace(/\/$/, '');
  const matching = d.receipts.filter((r) => r.draft?.matches).length;

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>رسیدهای چاپگر</h1><div className="muted">رسیدهایی که نرم‌افزار فروش شما چاپ کرده؛ با یک لمس فاکتور می‌شوند</div></div>
        <div className="topbar-actions"><Link href="/sell" className="btn">ثبت فروش</Link></div>
      </header>

      {!on && <p className="notice">چاپگر مجازی روی سرور خاموش است (<code>PRINTER_AGENT_ENABLED</code>). تا روشن نشود، رسیدی نمی‌رسد.</p>}
      {q.ok && <p className="notice" role="status">فاکتور {q.ok} ثبت شد.</p>}
      {q.all && <p className="notice" role="status">{faInt(Number(q.all))} رسید جور ثبت شد{Number(q.failed) > 0 ? `؛ ${faInt(Number(q.failed))} رسید ثبت نشد و منتظر بررسی شماست` : ''}.</p>}

      <section className="section" aria-labelledby="pending-h">
        <div className="section-head"><h2 id="pending-h">منتظر ثبت</h2><span className="muted">{faInt(d.pending)} رسید</span></div>
        {matching > 0 && (
          <form action={recordMatchingPrintedAction} style={{ marginBlockEnd: 12 }}>
            <button type="submit" className="btn btn-primary">ثبت همه رسیدهای جور ({faInt(matching)})</button>
            <span className="muted"> · فقط رسیدهایی که جمع اقلامشان با جمع خود رسید یکی است</span>
          </form>
        )}
        {d.receipts.length === 0 ? <p className="muted">رسیدی منتظر نیست.</p> : d.receipts.map((r) => (
          <div key={r.id} className="card" style={{ marginBlockEnd: 12 }}><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <div className="section-head"><strong>{faDate(r.printed_at.slice(0, 10))} · {time(r.printed_at)}</strong><span className="muted">{r.agent}</span></div>
            {r.image_only || !r.draft ? (
              <p className="notice" style={{ margin: 0 }}>این رسید به شکل تصویر چاپ شده و متنش خوانده نمی‌شود. اگر همه رسیدها این‌طورند، در نرم‌افزار فروش چاپ «متنی» یا چاپگر «Generic / Text Only» را انتخاب کنید.</p>
            ) : (
              <>
                {r.draft.items.length > 0 ? (
                  <div className="table-wrap"><table className="table-stack">
                    <thead><tr><th>کالا</th><th className="num">تعداد</th><th className="num">قیمت</th><th className="num">جمع</th></tr></thead>
                    <tbody>{r.draft.items.map((i) => (
                      <tr key={`${i.product_id}-${i.price}`}><td>{i.name}{i.price_from_list ? <span className="muted"> (قیمت از فهرست کالا)</span> : null}</td>
                        <td className="num">{faInt(i.qty)}</td><td className="num">{toman(i.price)}</td><td className="num">{toman(i.qty * i.price)}</td></tr>
                    ))}</tbody>
                  </table></div>
                ) : <p className="muted" style={{ margin: 0 }}>کالایی از فهرست کالاها در این رسید پیدا نشد.</p>}
                <p style={{ margin: 0 }}>
                  {r.draft.matches ? '✅ جور است: ' : r.draft.total != null ? '⚠ جور نیست: ' : ''}
                  {r.draft.total != null ? `جمع رسید ${toman(r.draft.total)}` : 'جمع رسید خوانده نشد'}
                  {r.draft.discount > 0 ? ` · تخفیف ${toman(r.draft.discount)}` : ''}
                  {` · ${PAY_FA[r.draft.pay ?? 'cash']}${r.draft.pay ? '' : ' (پیش‌فرض)'}`}
                  {r.draft.phone ? ` · مشتری ${r.draft.phone}` : ''}{r.draft.rial ? ' · مبالغ رسید ریالی بود' : ''}
                </p>
                {r.draft.unmatched.length > 0 && <p className="muted" style={{ margin: 0 }}>پیدا نشد (ثبت نمی‌شود): {r.draft.unmatched.join('، ')}</p>}
              </>
            )}
            <details><summary className="muted">متن رسید</summary><pre style={{ whiteSpace: 'pre-wrap', margin: 0 }} data-no-clamp>{r.body || '—'}</pre></details>
            <div className="inline-form">
              {r.draft && r.draft.items.length > 0 && (
                <form action={recordPrintedAction}><input type="hidden" name="id" value={r.id} /><button type="submit" className="btn btn-primary">ثبت</button></form>
              )}
              <form action={ignorePrintedAction}><input type="hidden" name="id" value={r.id} /><button type="submit" className="btn">نادیده</button></form>
            </div>
          </div></div>
        ))}
      </section>

      {owner && (
        <section className="section" aria-labelledby="agents-h">
          <div className="section-head"><h2 id="agents-h">کامپیوترهای وصل</h2></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 10 }}>
            {d.agents.length > 0 && (
              <ul style={{ margin: 0 }}>{d.agents.map((a) => (
                <li key={a.id}>{a.name} · {a.revoked_at ? 'قطع شده' : a.last_seen_at ? `آخرین رسید ${faDate(a.last_seen_at.slice(0, 10))}` : 'هنوز رسیدی نفرستاده'}
                  {!a.revoked_at && <form action={revokePrinterAgentAction} style={{ display: 'inline' }}><input type="hidden" name="id" value={a.id} /> <button type="submit" className="btn">قطع</button></form>}
                </li>
              ))}</ul>
            )}
            <NewPrinterAgent appUrl={appUrl} />
            <details>
              <summary><strong>راه‌اندازی روی کامپیوتر فروشگاه (ویندوز)</strong></summary>
              <ol style={{ marginBlockEnd: 0 }}>
                <li>Node.js (نسخه ۱۸ یا بالاتر) را از nodejs.org نصب کنید.</li>
                <li><a href="/kimia-printer-agent.mjs" download>برنامه چاپگر مجازی</a> را در یک پوشه ذخیره کنید و دستوری را که بالا ساخته شد در همان پوشه اجرا کنید. به جای «نشانی چاپگر واقعی» نشانی و درگاه چاپگر رسید را بگذارید؛ اگر چاپگر USB است و اشتراک‌گذاری شده، <code dir="ltr">--forward-share \\localhost\نام-اشتراک</code>.</li>
                <li>در ویندوز: Settings ← Printers ← Add printer ← «The printer that I want isn&apos;t listed» ← افزودن با TCP/IP: نشانی <code dir="ltr">127.0.0.1</code>، درگاه <code dir="ltr">9100</code>، نوع RAW؛ راه‌انداز «Generic / Text Only»؛ نام «Kimia».</li>
                <li>در نرم‌افزار فروش، چاپگر رسید را «Kimia» بگذارید. یک فاکتور آزمایشی چاپ کنید: رسید کاغذی باید مثل قبل چاپ شود و اینجا در «منتظر ثبت» بیاید.</li>
                <li>برای اینکه با روشن شدن کامپیوتر خودش اجرا شود، دستور را در یک فایل <code dir="ltr">.bat</code> بگذارید و در Startup ویندوز قرار دهید.</li>
              </ol>
              <p className="muted" style={{ marginBlockEnd: 0 }}>اگر نرم‌افزار فروش رسید را به شکل تصویر چاپ کند، متنی برای خواندن نیست و رسید «تصویری» نشان داده می‌شود. رمز اتصال فقط روی همان کامپیوتر بماند؛ اگر لو رفت، «قطع» بزنید و اتصال تازه بسازید.</p>
            </details>
          </div></div>
        </section>
      )}
    </main>
  );
}
