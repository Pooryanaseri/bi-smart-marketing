import { Choice } from './choice';
import { choices } from '@/modules/support/options';
import SolarDate from '../solar-date';
import { economy, resources, phases, feedback, quality } from '@/modules/support/discovery';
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
      throw Error('میز مربی را تازه کن.');
    await withTenant(claimsFor(c, store), async (db) => {
      const r = await road(db, day);
      if (!r?.edit || !r.allowed) throw Error('اجازه ثبت جلسه نداری.');
      form.set('version', '95');
      if (!(await recordMeeting(db, day, version, form))) return;
      await dispatch(db, day);
    });
    revalidatePath('/', 'layout');
  });
}
export function Meeting({ route: r, store }: { route: Road; store: string }) {
  const s = r.f.session,
    d = r.pendingDraft,
    a = d?.answers ?? s?.answers;
  const assessment = a?.guided ? quality(a) : null;
  const state = d && assessment ? assessment.phase : r.active ? 'running' : 'completed';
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
  const sector = choices(r.f.trade);
  const shared = (key: string): string[] =>
    String(r.profile?.[key] ?? '')
      .split('، ')
      .filter(Boolean);
  const options: Record<string, string[]> = {
    audience: [...shared('market'), ...sector.market],
    need: [...shared('need'), ...sector.need],
    advantage: [...shared('advantage'), ...sector.advantage],
    competitor: ['خرید اینترنتی', 'فروشگاه نزدیک', 'خرید دست دوم', 'تعویق خرید'],
    worked: sector.channels,
    failed: sector.channels,
    peak: ['پایان هفته', 'ابتدای ماه', 'آخر ماه', 'پیش از مناسبت‌ها', 'فصل سفر'],
    complement: sector.niche,
    evidenceSource: ['فاکتورهای هفته اخیر', 'دفتر فروش ماه قبل', 'گزارش صندوق دیروز', 'برآورد مالک'],
    branch: [...r.branches, 'شیفت صبح', 'شیفت عصر', 'حضوری', 'آنلاین'],
    constraint: [...shared('limits'), ...sector.limits],
    comparison: ['هفته قبل', 'ماه قبل', 'روز مشابه هفته قبل', 'شیفت مشابه'],
    moneyNote: ['دریافت نقدی', 'اقساط ماهانه', 'پس از تحویل', 'بخشی پیش از تحویل'],
    stockLimit: ['کمبود موجودی', 'تأخیر تأمین', 'کمبود نیروی کار', 'ظرفیت محدود تحویل'],
    source: ['در صندوق هنگام مراجعه', 'در کیمیا هنگام فروش', 'دفتر پایان شیفت', 'فایل حسابداری روزانه'],
    restriction: [...shared('exclusions'), ...sector.exclude],
  };
  const note = (key: keyof Answers, label: string) => (
    <label>
      {label}
      <Choice name={key} items={options[key] ?? []} value={String(a?.[key] ?? '')} />
    </label>
  );
  const field = (key: string, label: string, value?: number | null) => (
    <label>
      {label}
      <input
        name={key}
        dir="ltr"
        defaultValue={value ?? d?.fields[key] ?? ''}
        inputMode="numeric"
        placeholder="نامشخص"
        maxLength={20}
      />
    </label>
  );
  return (
    <>
      {assessment && (
        <section aria-label="بازخورد جلسه">
          <strong>
            {phases[state]} · کیفیت فرایند {n(assessment.score)} از ۱۰۰
          </strong>
          {d && <p>پیش‌نویس در آمار جلسات و برنامه اجرایی محاسبه نشده است.</p>}
          <ul>
            {feedback(assessment.flags)
              .slice(0, 3)
              .map((t) => (
                <li key={t}>{t}</li>
              ))}
          </ul>
          {assessment.options.length > 0 && (
            <small>راه‌های سازگار · {assessment.options.map((k) => methods[k]).join('، ')}</small>
          )}
        </section>
      )}
      {s && a && !d && (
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
      {!d && <Plan r={r} store={store} />}
      {r.edit && !r.active && (
        <details className="home-more">
          <summary>{d ? 'ادامه پیش‌نویس' : s ? 'مرور و ثبت جلسه بعدی' : 'جلسه شروع با مالک'}</summary>
          <form
            key={d?.id ?? s?.id ?? store}
            className="stack-form"
            action={save.bind(null, store, r.day, s?.id ?? '')}
          >
            <input name="draftId" type="hidden" value={d?.id ?? ''} />
            <details>
              <summary>قرار بعدی با مالک (اختیاری)</summary>
              <p>
                با توافق مالک ثبت کنید. پس از نهایی کردن جلسه، زمان قرار در «پرونده رشد» نمایش داده می‌شود. در
                این بخش تماس و پیام خودکار انجام نمی‌شود.
              </p>
              <label>
                روز جلسه بعد
                <SolarDate name="nextMeeting" min={r.day} defaultValue={d?.answers.nextMeeting} />
              </label>
              <label>
                ساعت تهران
                <input type="time" name="nextTime" defaultValue={d?.answers.nextTime} />
              </label>
              <label>
                روش جلسه
                <select name="nextChannel" defaultValue={d?.answers.nextChannel}>
                  <option value="phone">تلفنی</option>
                  <option value="visit">حضوری</option>
                  <option value="online">آنلاین با ابزار بیرونی</option>
                </select>
              </label>
            </details>
            <Intake
              canLaunch={!!(r.canLaunch && (!r.f.trial || r.f.trial.expired))}
              initial={a?.depth ?? (!r.f.orders && !r.f.requests ? 'quick' : 'standard')}
            >
              <div key="discovery" className="intake-section">
                {s && (
                  <label>
                    از کار قبلی چه یاد گرفتیم و چرا ادامه می‌دهیم یا تغییر می‌دهیم؟
                    {s.answers.guided && r.last?.meetingId === s.id && r.last.result && (
                      <input name="reviewRequired" type="hidden" value="yes" />
                    )}
                    <Choice
                      name="learning"
                      value={d?.answers.learning}
                      items={['بهبود دیده شد', 'تغییر محسوسی نبود', 'افت بیشتر شد', 'داده کافی نداریم']}
                    />
                  </label>
                )}
                <Discovery a={a} topics={r.topics} barriers={sector.barriers} />
              </div>
              <div key="business" className="intake-section">
                <p>
                  با مالک روی یک محصول یا خدمت تمرکز کنید. سؤال‌های عددی اختیاری‌اند. صفر یعنی هیچ، جای خالی
                  یعنی نمی‌دانیم.
                </p>
                <label>
                  ۱ · فروش کدام کالا یا خدمت در اولویت است؟
                  <Choice
                    name="product"
                    value={a?.product}
                    limit={60}
                    items={[...shared('niche'), ...sector.niche]}
                  />
                </label>
                <SessionFields previous={a} models={models} />
                {select('channel', 'مشتری معمولاً از کجا می‌آید؟', channels, a?.channel ?? 'unknown')}
                <div className="standard-intake intake-section">
                  {note('audience', 'مشتری اصلی کیست؟ مشخصات شخصی ننویسید.')}
                  {note('need', 'مشتریان معمولاً برای چه نیازی مراجعه می‌کنند؟')}
                  {note('advantage', 'به زبان مشتری چرا از شما بخرد؟ فقط عبارت قابل انتشار بنویسید.')}
                  <details>
                    <summary>۲ · الگوهای تکرارشونده را مرور کنید</summary>
                    {note('competitor', 'مشتری چه جایگزینی دارد و چرا؟')}
                    {note('worked', 'کدام مسیر قبلاً مشتری آورد؟')}
                    {note('failed', 'کدام مسیر نتیجه نداد؟')}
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
              </div>
              <div key="evidence" className="intake-section">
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
                  {select('coach', 'مشاهده مستقل مربی از مانع اصلی', barriers, a?.coach)}
                  <div className="deep-intake intake-section">
                    {(r.branches.length > 1 || a?.branchScope) && (
                      <>
                        {select(
                          'branchScope',
                          'شعبه اجرا و سنجش فاکتور',
                          { '': 'کل فروشگاه', ...Object.fromEntries(r.branches.map((b) => [b, b])) },
                          a?.branchScope,
                        )}
                        <small>
                          فقط صندوق‌های متصل همین شعبه و فاکتورهای آن شمرده می‌شوند. آمار کلی فروشگاه جداست.
                        </small>
                        {note('branch', 'در کدام شعبه، کانال یا شیفت مشکل شدیدتر است؟')}
                      </>
                    )}
                    {note('constraint', 'چه مقدار زمان، پول یا موجودی برای آزمون در دسترس است؟')}
                    {note('comparison', 'کدام شعبه یا دوره مشابه را برای سنجش انتخاب می‌کنیم؟')}
                  </div>
                </div>
              </div>
              <div key="capacity" className="intake-section">
                {select('economy', 'اگر سفارش بیشتر شود، پول و توان تحویل چطور است؟', economy, a?.economy)}
                {note('moneyNote', 'پول چه زمانی دریافت می‌شود؟')}
                {select('resources', 'چه امکاناتی برای این آزمون دارید؟', resources, a?.resources)}
                {note('stockLimit', 'محدودیت موجودی، زمان تحویل یا ظرفیت چیست؟')}
                {note('source', '۴ · فروش و درخواست‌ها کجا و چه زمانی ثبت می‌شود؟')}

                {select('budget', 'مجوز هزینه جذب', budgets, a?.budget)}
                {note('restriction', 'خط قرمز مالک در تماس، پیشنهاد یا اجرا چیست؟')}
                <div className="standard-intake intake-section">
                  {r.canLaunch && (!r.f.trial || r.f.trial.expired) ? (
                    <details>
                      <summary>۵ · هدف اختیاری فروش در دوره</summary>
                      {select('kind', 'وضعیت فروشگاه', kinds, d?.fields.kind || 'existing')}
                      {field('baseline', 'فروش معمول همین تعداد روز به تومان')}
                      {field('desired', 'خواسته مالک به تومان')}
                      {field('agreed', 'هدف عملیاتی توافق‌شده به تومان')}
                      {field('cost', 'هزینه ثابت دوره به تومان')}
                      {field('margin', 'از هر ۱۰۰ تومان پس از هزینه‌های متغیر چقدر می‌ماند؟')}
                      <p>
                        ظرفیت سقف است. بدون توافق، فروش معمول مبناست. مبلغ هدف آزمایشی تا پایان دوره ثابت است.
                      </p>
                    </details>
                  ) : (
                    <small>هدف موجود بدون تغییر می‌ماند.</small>
                  )}
                </div>
              </div>
              <div key="agreement" className="intake-section">
                <Agreement a={a} solo={!r.f.staff && !!r.f.owners} suggested={d?.answers.action ?? 'none'} />
              </div>
            </Intake>
          </form>
        </details>
      )}
    </>
  );
}
