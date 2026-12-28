import { methods } from '@/modules/support/cycle';
import { Intake, Discovery, Agreement, SessionFields } from './session-fields';
import { Plan } from './plan';
import type { Answers } from '@/modules/support/interview';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt as n, faToman } from '@/lib/format';
import { claimsFor } from '@/modules/support';
import { road, dispatch, type Road } from '@/modules/support/road';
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
      form.set('version', '93');
      await recordMeeting(db, day, version, form);
      await dispatch(db, day);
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
  const note = (key: keyof Answers, label: string) => (
    <label>
      {label}
      <input
        name={key}
        maxLength={100}
        defaultValue={String(a?.[key] ?? '')}
        placeholder="اگر مشخص نیست خالی بگذار"
      />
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
      <Plan r={r} store={store} />
      {r.edit && !r.active && (
        <details className="home-more">
          <summary>{s ? 'مرور و ثبت جلسه بعدی' : 'جلسه شروع با مالک'}</summary>
          <form
            key={s?.id ?? store}
            className="stack-form"
            action={save.bind(null, store, r.day, s?.id ?? '')}
          >
            <Intake initial={a?.depth ?? (!r.f.orders && !r.f.requests ? 'quick' : 'standard')}>
              {s && (
                <label>
                  از کار قبلی چه یاد گرفتیم و چرا ادامه می‌دهیم یا تغییر می‌دهیم؟
                  <input name="learning" maxLength={100} />
                </label>
              )}
              <Discovery a={a} />
              <p>
                با مالک روی یک محصول یا خدمت تمرکز کنید. سؤال‌های عددی اختیاری‌اند. صفر یعنی هیچ، جای خالی
                یعنی نمی‌دانیم.
              </p>
              <label>
                ۱ · فروش کدام کالا یا خدمت در اولویت است؟
                <input
                  name="product"
                  required
                  maxLength={60}
                  defaultValue={a?.product}
                  placeholder="مثلاً النگوی سبک، بدون مشخصات مشتری"
                />
              </label>
              <SessionFields previous={a} models={models} />
              {select('channel', 'مشتری معمولاً از کجا می‌آید؟', channels, a?.channel ?? 'unknown')}
              <div className="standard-intake intake-section">
                {note('audience', 'مشتری اصلی کیست؟ مشخصات شخصی ننویسید.')}
                {note('need', 'آخرین مشتری برای حل چه مسئله‌ای آمد؟')}
                {note('advantage', 'به زبان مشتری چرا از شما بخرد؟ فقط عبارت قابل انتشار بنویسید.')}
                <details>
                  <summary>۲ · از آخرین فروش موفق و فرصت ازدست‌رفته بپرس</summary>
                  {note('competitor', 'مشتری چه جایگزینی دارد و چرا؟')}
                  {note('worked', 'کدام کار قبلاً مشتری آورد؟ نتیجه چه بود؟')}
                  {note('failed', 'چه کاری جواب نداد و چرا؟')}
                  {select('historyGood', 'کدام روش قبلاً جواب داد؟', methods, a?.historyGood)}
                  {select('historyBad', 'کدام روش را بدون تغییر تکرار نکنیم؟', methods, a?.historyBad)}
                  {note('peak', 'روزهای شلوغ، تعطیلی و تغییرات فصلی؟')}
                  {note('complement', 'کدام مکمل موجود و قابل پیشنهاد است؟')}
                  {field(
                    'publicPrice',
                    'قیمت قابل اعلام به تومان، برای قیمت متغیر خالی بگذار',
                    a?.publicPrice,
                  )}
                </details>
              </div>
              {select('barrier', '۳ · به نظر مالک کجا فروش را از دست می‌دهیم؟', barriers, a?.reported)}
              <div className="standard-intake intake-section">
                {field('duration', 'طول برنامه به روز، از ۳۰ تا ۳۶۵', a?.duration ?? 30)}
                <details>
                  <summary>با هم یک روز عادی را از روی صندوق یا دفتر مرور کنید</summary>
                  {note('evidenceSource', 'مبنای اعداد و تاریخ آن چیست؟ تخمین یا سند؟')}
                  {field('visits', 'چند نفر مراجعه یا پیام می‌دهند؟', a?.visits)}
                  {field('purchases', 'از همان‌ها چند نفر می‌خرند؟', a?.purchases)}
                  <details>
                    <summary>روز مشابهی برای مقایسه داریم؟</summary>
                    <small>فقط برای همان کانال و مشتریانی که زمان تصمیمشان گذشته است.</small>
                    {field('previousVisits', 'تعداد مراجعه در روز مشابه قبلی', a?.previousVisits)}
                    {field('previousPurchases', 'تعداد خریدار از همان مراجعه‌ها', a?.previousPurchases)}
                  </details>
                  {field('buyers', 'حداکثر چند خرید را می‌توانید انجام دهید؟', a?.buyers)}
                  {field('ticket', 'میانگین یک خرید به تومان', a?.ticket)}
                  {field('days', 'تعداد روز کاری در کل دوره', a?.days)}
                  {field('cycle', 'از اولین تماس تا تصمیم چند روز طول می‌کشد؟', a?.cycle)}
                </details>
                {select('coach', 'مشاهده مستقل پشتیبان از مانع اصلی', barriers, a?.coach)}
                <div className="deep-intake intake-section">
                  {note('branch', 'در کدام شعبه، کانال یا شیفت مشکل شدیدتر است؟')}
                  {note('constraint', 'چه مقدار زمان، پول یا موجودی برای آزمون در دسترس است؟')}
                  {note('comparison', 'کدام شعبه یا دوره مشابه را برای سنجش انتخاب می‌کنیم؟')}
                </div>
              </div>
              {note('stockLimit', 'محدودیت موجودی، زمان تحویل یا ظرفیت چیست؟')}
              {note('source', '۴ · فروش و درخواست‌ها کجا و چه زمانی ثبت می‌شود؟')}

              {select('budget', 'مجوز هزینه جذب', budgets, a?.budget)}
              {note('restriction', 'خط قرمز مالک در تماس، پیشنهاد یا اجرا چیست؟')}
              <Agreement
                a={a}
                solo={!r.f.staff && !!r.f.owners}
                suggested={s && !r.decision ? r.next : 'none'}
              />
              <div className="standard-intake intake-section">
                {r.canLaunch && (!r.f.trial || r.f.trial.expired) ? (
                  <details>
                    <summary>۵ · هدف اختیاری فروش در دوره</summary>
                    {select('kind', 'وضعیت فروشگاه', kinds, 'existing')}
                    {field('baseline', 'فروش معمول همین تعداد روز به تومان')}
                    {field('desired', 'خواسته مالک به تومان')}
                    {field('agreed', 'هدف عملیاتی توافق‌شده به تومان')}
                    {field('cost', 'هزینه ثابت دوره به تومان')}
                    {field('margin', 'از هر ۱۰۰ تومان پس از هزینه‌های متغیر چقدر می‌ماند؟')}
                    <p>
                      ظرفیت سقف است. بدون توافق، فروش معمول مبناست. مبلغ هدف آزمایشی تا پایان دوره ثابت است.
                    </p>
                    <button className="btn btn-primary" type="submit" name="start" value="yes">
                      ثبت جلسه و فعال‌سازی هدف آزمایشی
                    </button>
                  </details>
                ) : (
                  <small>هدف موجود بدون تغییر می‌ماند.</small>
                )}
              </div>
            </Intake>
            <button type="submit" className="btn">
              ثبت جلسه بدون تغییر هدف
            </button>
            <small>
              جلسه جدید، سنجش مرحله را تازه می‌کند. جمع فروش و درخواست‌های باز در خلاصه برنامه می‌ماند.
            </small>
          </form>
        </details>
      )}
    </>
  );
}
