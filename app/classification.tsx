import Link from 'next/link';
import { notFound, redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { amOperator } from '@/modules/billing';
import { claimsFor } from '@/modules/support';
import { faInt, faToman } from '@/lib/format';
import { industryOptions, kitOf } from '@/lib/industry-kits.mjs';
import { modes, approach, type Model, type Mode } from '@/modules/acquisition/adaptive';

export type Query = { store?: string; state?: string };
type Section = '/support' | '/admin';
type Report = Model & { shop: string; suggested: Mode; editable: boolean; revision: string };
async function access(section: Section, id: string, change?: Record<string, string>) {
  const c = section === '/admin' ? await getSessionClaims('/admin') : await getSessionClaims('/support');
  if (!c || (section === '/support' && c.seller_role !== 'support')) return null;
  const context = section === '/support' ? claimsFor(c, id) : { ...c, seller_id: '' };
  return withTenant(context, async (db) => {
    if (section === '/admin' && !(await amOperator(db))) return null;
    return (await db.query('select public.store_classification($1,$2) r', [id, change ?? null])).rows[0]
      .r as Report;
  });
}
export default async function Classification({ section, query }: { section: Section; query: Query }) {
  const id = query.store;
  if (!id || !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id)) notFound();
  const x = await access(section, id).catch((e) => {
    if (e.code === '42501') return null;
    throw e;
  });
  if (!x) notFound();
  const revision = x.revision;
  async function save(form: FormData) {
    'use server';
    const industry = String(form.get('industry') ?? '');
    const mode = String(form.get('mode') ?? 'invalid');
    const url = section + '/classify?store=' + id + '&state=';
    if (!kitOf(industry) || (mode !== '' && (!Object.hasOwn(modes, mode) || mode === 'cold')))
      redirect(url + 'invalid');
    const state = await access(section, id!, { industry, mode, revision })
      .then((r) => (r ? 'saved' : 'denied'))
      .catch((e) => (e.code === '40001' ? 'stale' : 'failed'));
    if (state === 'saved') revalidatePath('/', 'layout');
    redirect(url + state);
  }
  return (
    <main className="shell">
      <Link href={section}>بازگشت به {section === '/admin' ? 'مدیریت اپ' : 'میز پشتیبان'}</Link>
      <h1>نوع کسب‌وکار · {x.shop}</h1>
      {query.state && (
        <p role="status" className="notice">
          {query.state === 'saved'
            ? 'تنظیمات فروشگاه ذخیره شد.'
            : query.state === 'stale'
              ? 'تنظیمات قبلاً تغییر کرده بود. وضعیت تازه را بررسی و دوباره انتخاب کن.'
              : 'ذخیره انجام نشد. مجوز و مقادیر را بررسی کن.'}
        </p>
      )}
      <section className="card card-body">
        <h2>مشتری‌ها چطور خرید می‌کنند؟</h2>
        {x.manual&&x.manual!==x.suggested&&<div className="notice">
          <strong>الگوی فعلی با پیشنهاد کیمیا فرق دارد.</strong>
          <p>فعلی · {modes[x.mode]} | پیشنهاد · {modes[x.suggested]}</p>
          {x.thin?'فعلاً با مالک درباره خریدهای قبلی صحبت کن.':<p>{approach({...x,mode:x.suggested})}</p>}
          {x.editable&&!x.thin&&kitOf(x.trade)&&<form action={save}>
           <input type="hidden" name="industry" value={x.trade}/><input type="hidden" name="mode" value=""/>
           <small>با بازگشت به حالت خودکار مجوز معرفی پس از یک خرید خاموش می‌شود.</small>
           <button className="btn btn-primary">استفاده از پیشنهاد خودکار</button></form>}
          <Link className="btn" href={section}>فعلاً حفظ تنظیم فعلی و بررسی با مالک</Link>
        </div>}
        <details><summary>دلیل پیشنهاد · فروش یک سال اخیر</summary>
        <p>
          {faInt(x.orders)} فاکتور تکمیل‌شده، {faInt(x.linked)} فاکتور دارای شناسه مشتری و {faInt(x.buyers)}{' '}
          خریدار شناسایی‌شده
        </p>
        <p>
          میانگین مبلغ فاکتور {x.ticket == null ? 'نامشخص' : faToman(x.ticket)} · فاصله معمول خرید{' '}
          {x.gap == null ? 'نامشخص' : faInt(x.gap) + ' روز'}
        </p>
        <p>
          از {faInt(x.eligible)} خریدار با حداقل ۹۰ روز فرصت، {faInt(x.repeats)} نفر ظرف ۹۰ روز دوباره خرید
          کردند. در بازه ۱۸۰ روزه، {faInt(x.twice)} نفر از {faInt(x.seasoned)} نفر برگشتند.
        </p>
        <p>
          پیشنهاد خودکار با صنف فعلی · <strong>{modes[x.suggested]}</strong>
        </p>
        </details>{x.thin && (
          <p className="notice">
            سابقه خرید یا شناسایی مشتریان کافی نیست. الگوی یک‌باره و پروژه‌ای را با مالک بررسی کن.
          </p>
        )}
        <p>
          الگوی فعال · {modes[x.mode]} ({x.manual ? 'انتخاب دستی' : 'خودکار'})
        </p>
        <p>{approach(x)}</p>
      </section>
      <section className="card card-body">
        <h2>صنف و الگوی خرید</h2>
        <p>صنف فعلی · {kitOf(x.trade)?.label ?? x.trade}</p>
        {x.editable ? (
          <form
            action={save}
            key={revision}
            style={{ display: 'grid', gap: 16, gridTemplateColumns: 'minmax(0,1fr)' }}
          >
            <label>
              صنف فروشگاه
              <select
                style={{ width: '100%' }}
                required
                name="industry"
                defaultValue={kitOf(x.trade) ? x.trade : ''}
              >
                <option value="" disabled>
                  صنف را انتخاب کن
                </option>
                {industryOptions().map((g) => (
                  <optgroup key={g.group} label={g.group}>
                    {g.options.map((o) => (
                      <option key={o.value} value={o.value}>
                        {o.label}
                      </option>
                    ))}
                  </optgroup>
                ))}
              </select>
            </label>
            <label>
              الگوی خرید
              <select style={{ width: '100%' }} name="mode" defaultValue={x.manual ?? ''}>
                <option value="">خودکار بر اساس صنف و فروش</option>
                {Object.entries(modes)
                  .filter(([k]) => k !== 'cold')
                  .map(([k, v]) => (
                    <option key={k} value={k}>
                      {v}
                    </option>
                  ))}
              </select>
            </label>
            <small>
              انتخاب دستی تا بازگشت به حالت خودکار باقی می‌ماند. تغییر الگو مجوز معرفی پس از یک خرید را
              غیرفعال می‌کند. مهلت برنامه‌های قبلی ثابت می‌ماند.
            </small>
            <button className="btn btn-primary">ذخیره برای {x.shop}</button>
          </form>
        ) : (
          <p>دسترسی شما فقط مشاهده است. برای تغییر، مالک باید ورود داده را فعال کند.</p>
        )}
      </section>
    </main>
  );
}
