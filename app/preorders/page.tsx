import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { getCategories, getPreorders, preorderText } from '@/modules/preorders';
import { ShareButtons } from '../i/[code]/share-buttons';
import { preorderActiveAction, preorderCreateAction, preorderNotifyAction } from './actions';

export const dynamic = 'force-dynamic';

/** «پیش‌فروش» (migration 0135): ask who wants an item before buying it. */
export default async function PreordersPage({ searchParams }: { searchParams: Promise<{ made?: string; notified?: string }> }) {
  const claims = await getSessionClaims('/preorders');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const { list, cats, store } = await withTenant(claims, async (db) => ({
    list: await getPreorders(db), cats: await getCategories(db),
    store: (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '',
  }));
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>پیش‌فروش</h1>
          <div className="muted">قبل از خرید جنس بپرسید چه کسی می‌خواهد؛ پول کمتری روی قفسه می‌خوابد</div>
        </div>
      </header>
      {sp.notified && (
        <p className="notice" role="status">
          {sp.notified === 'dup' ? 'پیام این پیش‌فروش قبلاً ساخته شده و منتظر تأیید شماست.' : 'پیام برای مشتریان آن دسته ساخته شد و در «امروز» منتظر تأیید شماست. تا تأیید نکنید چیزی فرستاده نمی‌شود.'}
          {' '}<Link href="/#dec-h">رفتن به «امروز»</Link>
        </p>
      )}

      {owner && (
        <details className="card" open={list.length === 0 || undefined}>
          <summary className="card-body"><strong>+ پیش‌فروش تازه</strong></summary>
          <form action={preorderCreateAction} className="card-body form-grid" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="key" value={randomUUID()} />
            <label>نام کالا<input name="title" required minLength={2} maxLength={120} /></label>
            <label>قیمت فروش (تومان)<input name="price" inputMode="numeric" dir="ltr" required /></label>
            <label>رسیدن حدود (مثل ۱۴۰۵/۰۸/۲۰)<input name="arrival" required dir="ltr" /></label>
            <label>تعدادی که واقعاً می‌آورید (اختیاری)<input name="cap" inputMode="numeric" dir="ltr" /></label>
            <label>دسته (برای خبر دادن به خریداران آن)
              <select name="category" defaultValue=""><option value="">—</option>{cats.map((c) => <option key={c.id} value={c.id}>{c.name}</option>)}</select>
            </label>
            <label style={{ gridColumn: '1 / -1' }}>توضیح کوتاه (اختیاری)<textarea name="description" maxLength={600} rows={2} /></label>
            <button type="submit" className="btn btn-primary">ساخت صفحه رزرو</button>
          </form>
        </details>
      )}

      <section aria-labelledby="list-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <h2 id="list-h" style={{ margin: 0 }}>پیش‌فروش‌ها</h2>
        {list.length === 0 && <p className="muted">هنوز پیش‌فروشی نساخته‌اید.</p>}
        {list.map((p) => {
          const url = `${base}/p/${p.code}`;
          const text = preorderText(store, p.title, toman(p.price), faDate(p.arrival_date), url);
          return (
            <article key={p.id} className={`card${sp.made === p.code ? ' just-made' : ''}`}>
              <div className="card-body" style={{ display: 'grid', gap: 8 }}>
                <div className="section-head"><h3 style={{ margin: 0 }}>{p.title}</h3>
                  <span className="muted">{toman(p.price)} · رسیدن {faDate(p.arrival_date)}{p.active ? '' : ' · بسته'}</span></div>
                <p style={{ margin: 0, fontSize: 16 }}>
                  <strong>{faInt(p.reserved)}</strong> عدد رزرو شد{p.cap ? ` از ${faInt(p.cap)}` : ''} ({faInt(p.people)} نفر).
                  {p.reserved > 0 ? ` یعنی دست‌کم ${toman(p.reserved * p.price)} فروش پیش از خرید جنس معلوم است.` : ''}
                </p>
                {p.list.length > 0 && (
                  <details>
                    <summary>رزروکنندگان (برای خبر دادن هنگام رسیدن)</summary>
                    <ul className="plain-list">
                      {p.list.map((r) => (
                        <li key={r.phone}><a href={`tel:0${r.phone.slice(3)}`} dir="ltr">0{r.phone.slice(3)}</a> · {r.name ?? r.customer ?? '—'} · {faInt(r.quantity)} عدد
                          {r.customer ? ` (مشتری: ${r.customer})` : ' (مشتری تازه)'}</li>
                      ))}
                    </ul>
                  </details>
                )}
                {p.active && <>
                  <p className="story-text">{text}</p>
                  <ShareButtons url={url} text={text.replace(`\n${url}`, '')} />
                </>}
                {owner && (
                  <div className="inline-form">
                    {p.active && p.category && p.audience > 0 && (
                      <form action={preorderNotifyAction}>
                        <input type="hidden" name="id" value={p.id} /><input type="hidden" name="code" value={p.code} />
                        <button type="submit" className="btn btn-primary">خبر به {faInt(p.audience)} مشتری که از «{p.category}» خریده‌اند (با تأیید شما)</button>
                      </form>
                    )}
                    <form action={preorderActiveAction}>
                      <input type="hidden" name="id" value={p.id} /><input type="hidden" name="active" value={String(!p.active)} />
                      <button type="submit" className="btn">{p.active ? 'بستن رزرو' : 'باز کردن دوباره'}</button>
                    </form>
                  </div>
                )}
              </div>
            </article>
          );
        })}
      </section>
    </main>
  );
}
