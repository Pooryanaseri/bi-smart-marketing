import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt as n, faToman } from '@/lib/format';
import { claimsFor } from '@/modules/support';
import { road, type Road } from '@/modules/support/road';
import { recordMeeting, models, channels, budgets } from '@/modules/support/interview';
import { kinds, barriers } from '@/modules/acquisition/launch';

async function save(store: string, day: string, version: string, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await getSessionClaims('/support');
    if (c?.seller_role !== 'support' || day !== businessToday() || day !== analyticsAsOf())
      throw Error('میز پشتیبان را تازه کن.');
    await withTenant(claimsFor(c, store), async (db) => {
      const r = await road(db, day);
      if (!r?.edit || !r.allowed) throw Error('اجازه ثبت جلسه نداری.');
      await recordMeeting(db, day, version, form);
    });
    revalidatePath('/', 'layout');
  });
}
export function Meeting({ route: r, store }: { route: Road; store: string }) {
  const s = r.f.session,
    a = s?.answers;
  const select = (key: string, label: string, items: Record<string, string>, value?: string) => (
    <label>
      {label}
      <select name={key} defaultValue={value}>
        {Object.entries(items).map(([v, t]) => (
          <option key={v} value={v}>
            {t}
          </option>
        ))}
      </select>
    </label>
  );
  const field = (key: string, label: string, value?: number | null) => (
    <label>
      {label}
      <input
        name={key}
        dir="ltr"
        defaultValue={value ?? ''}
        inputMode="numeric"
        placeholder="نامشخص"
        maxLength={20}
      />
    </label>
  );
  return (
    <>
      {s && a && (
        <section>
          <strong>
            جلسه {faDate(s.day)} · {a.product}
          </strong>
          <p>
            {models[a.model]} · {channels[a.channel]} · {budgets[a.budget]}
          </p>
          <small>
            برداشت مالک · {barriers[a.reported]} | فرضیه فعلی · {barriers[a.barrier]}
          </small>
          <p>
            از جلسه تا امروز · {n(s.requests)} درخواست، {n(s.followed)} پیگیری، {n(s.orders)} فروش و{' '}
            {faToman(s.linked)} فروش متصل به درخواست
          </p>
          {a.slow && (
            <small>
              برای این فروشگاه موعد تصمیم و مذاکره‌ها را ملاک پیگیری بگیر. مبلغ پیشنهاد فروش قطعی نیست.
            </small>
          )}
        </section>
      )}
      {r.edit && (
        <details className="home-more">
          <summary>{s ? 'مرور و ثبت جلسه بعدی' : 'جلسه شروع با مالک'}</summary>
          <form className="stack-form" action={save.bind(null, store, r.day, s?.id ?? '')}>
            <p>
              با مالک روی یک محصول یا خدمت تمرکز کنید. سؤال‌های عددی اختیاری‌اند. صفر یعنی هیچ، جای خالی یعنی
              نمی‌دانیم.
            </p>
            <label>
              این ماه فروش چه چیزی مهم‌تر است؟
              <input
                name="product"
                required
                maxLength={60}
                defaultValue={a?.product}
                placeholder="مثلاً النگوی سبک، بدون مشخصات مشتری"
              />
            </label>
            {select('model', 'مشتری چطور خرید می‌کند؟', models, a?.model ?? 'unknown')}
            {select('channel', 'معمولاً از کجا می‌آید؟', channels, a?.channel ?? 'unknown')}
            {select('barrier', 'به نظر مالک کجا فروش را از دست می‌دهیم؟', barriers, a?.reported)}
            {select('budget', 'هزینه جذب', budgets, a?.budget)}
            <details>
              <summary>رفت‌وآمد و ظرفیت یک روز معمولی</summary>
              {field('visits', 'چند نفر مراجعه یا پیام می‌دهند؟', a?.visits)}
              {field('purchases', 'از همان‌ها چند نفر می‌خرند؟', a?.purchases)}
              {field('buyers', 'حداکثر چند خرید را می‌توانید انجام دهید؟', a?.buyers)}
              {field('ticket', 'میانگین یک خرید به تومان', a?.ticket)}
              {field('days', 'روز کاری در ۳۰ روز', a?.days)}
              {field('cycle', 'از اولین تماس تا تصمیم چند روز طول می‌کشد؟', a?.cycle)}
            </details>
            {r.canLaunch && (!r.f.trial || r.f.trial.expired) ? (
              <details>
                <summary>توافق بر سر فروش ۳۰ روز آینده</summary>
                {select('kind', 'وضعیت فروشگاه', kinds, 'existing')}
                {field('baseline', 'فروش معمول ۳۰ روز به تومان')}
                {field('desired', 'خواسته مالک به تومان')}
                {field('agreed', 'هدف عملیاتی توافق‌شده به تومان')}
                {field('cost', 'هزینه ثابت دوره به تومان')}
                {field('margin', 'از هر ۱۰۰ تومان پس از هزینه‌های متغیر چقدر می‌ماند؟')}
                <p>ظرفیت سقف است. بدون توافق، فروش معمول مبناست. مبلغ هدف آزمایشی تا پایان دوره ثابت است.</p>
                <button className="btn btn-primary" type="submit" name="start" value="yes">
                  ثبت جلسه و فعال‌سازی هدف آزمایشی
                </button>
              </details>
            ) : (
              <small>هدف موجود بدون تغییر می‌ماند.</small>
            )}
            <button type="submit" className="btn">
              ثبت جلسه بدون تغییر هدف
            </button>
            <small>
              بعد از ثبت، پیشنهاد را مرور کن و همان یک کار را به مسئول اجرا بسپار. ثبت جلسه جدید سنجش را از
              امروز شروع می‌کند.
            </small>
          </form>
        </details>
      )}
    </>
  );
}
