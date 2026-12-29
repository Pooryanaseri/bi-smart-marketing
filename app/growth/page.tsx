import {Brief} from "../diagnosis-ui/panel";
import {Focus} from '../focus';
import {focus as growthFocus} from '@/modules/acquisition/focus';
import {Adaptive} from '../acquisition/adaptive';
import {pipeline} from '@/modules/acquisition/adaptive';
import {insight,opportunities} from '@/modules/hub/commerce';
import Priority from '../acquisition/priority';
import {capacityFor,storeGoal} from '@/modules/acquisition/daily';

import {currentPlan,installed,progress} from '@/modules/acquisition/plan';
import {summary as hubSummary,available as hubReady} from '@/modules/hub/data';
import {coach as acquisitionCoach} from '@/lib/acquisition-plan';
import {displayPulse,readPulse, PulseCard} from './pulse';
import { Share } from '../growth/handoff';
import { cases } from '@/modules/coaching/cases';
import { ComponentFields } from './components';
import { componentSummary } from '@/lib/growth-components';
import { Scorecard, Forecast } from './quality';
import { forecastText } from '@/lib/growth-quality';
import {Strategy} from './strategy';
import { ActionBoard } from './board';
import { Cycle, PracticeReview } from './cycle';
import { habits, practiceResults } from '@/lib/growth-cycle';
import { TodayLimits } from './personal';
import { constraints, describe, personalPrompt, parseLimits } from '@/lib/growth-dialog';
import { work } from '@/lib/growth-target';
import { Reasons, Evidence } from './evidence';
import { DailyTarget, ProgressAgainstGoal, ResourceFields } from './target';
import { PathCard, Practice, CampaignCard, Result } from './review';
import { Debrief } from './debrief';
import { learn, schedule, assessmentBasis, reviewAdvice, followupOutcomes } from '@/lib/growth-review';
import { Followup } from './followup';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faInt } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import {
  plusDays,
  barriers,
  decisions,
  levels,
  nextStep,
  reflection,
  periods,
  sectors,
  tracks,
} from '@/lib/coaching.mjs';
import { readJournal, growthContext, type Snapshot, type Plan } from '@/modules/coaching';
import { saveGrowth } from './actions';
import { Session, Check, Hidden, Submit, AskCoach } from './session';
import { metrics, observed, milestones, managerPractice, counters } from '@/lib/growth-guidance';
import css from './growth.module.css';

export const dynamic = 'force-dynamic';
function Comparison({ start, end }: { start: Snapshot; end: Snapshot }) {
  return (
    <div className={css.group}>
      <div className={css.grid}>
        {[start, end].map((s, i) => (
          <div key={i} className={css.tile}>
            <strong>
              {i ? 'مرور' : 'شروع'} · {faDate(s.asOf)}
            </strong>
            <div>فاکتور در ۷ روز اخیر · {faInt(s.orders)}</div>
            <div>میانگین فاکتور · {toman(s.basket)}</div>
            <div>درآمد دوره · {toman(s.actual)}</div>
            <div>سود دوره · {toman(s.profit)}</div>
          </div>
        ))}
      </div>
      <small>
        {start.end !== end.end ? 'دوره هدف تغییر کرده و جمع دوره‌ها قابل مقایسه نیست. ' : ''}
        {Date.parse(end.asOf) - Date.parse(start.asOf) < 604800000 ? 'بازه‌های هفتگی هم‌پوشانی دارند. ' : ''}
        این اعداد تغییر هم‌زمان را نشان می‌دهند. اثر مستقل اقدام نیاز به بررسی جداگانه دارد.{' '}
        <Link href="/goal/decisions">سنجش نتیجه اقدامات</Link>
      </small>
    </div>
  );
}
function Study({ a, s }: { a: Plan; s: Snapshot }) {
  const k = a.metric;
  const now = k ? observed(s, k) : null;
  const start = k ? observed(a.baseline, k) : null;
  return (
    <div className={css.group}>
      {a.path && <p>مسیر ۹۰ روزه · {a.path.title}</p>}
      {a.tactic && <p>روش من · {a.tactic}</p>}
      {a.test && <p>روش آزمون · {a.test}</p>}
      {a.risk && <p>توضیح دیگر · {a.risk}</p>}
      {a.evidence && <p>شاهد شروع · {a.evidence}</p>}
      {a.causes?.length ? (
        <details>
          <summary>زنجیره چراها</summary>
          <ol>
            {a.causes.map((t, i) => (
              <li key={i}>{t}</li>
            ))}
          </ol>
        </details>
      ) : null}
      {a.hypothesis && <p>فرضیه من · {a.hypothesis}</p>}
      {a.disproof && <p>شاهدی که فرض را رد می‌کند · {a.disproof}</p>}
      {k && a.threshold != null && (
        <div className={css.tip}>
          <b>نمای اولیه · {metrics[k]} در ۷ روز اخیر</b>
          <p>
            شروع {faInt(start)} · مشاهده {faInt(now)} · حد مطلوب {faInt(a.threshold)}
          </p>
          <small>
            نمای جاری ممکن است شامل امروز یا روزهای پس از موعد باشد. برای تصمیم، سنجش هفته‌های کامل را ببین.
          </small>
        </div>
      )}
    </div>
  );
}
const messages: Record<string, string> = {
  verifyMethod: 'گزارش اجرای روش امروز ثبت شد.',
  portfolio: 'تعهد هفتگی ثبت شد. اجرا را در ابزار هر اقدام انجام بده.',
  scenario: 'مقایسه هفتگی به‌روز شد.',
  dayAction: 'تعهد امروز با سهم پیشنهادی ثبت شد.',
  path: 'مسیر ۹۰ روزه آغاز شد.',
  finishPath: 'مسیر بسته شد.',
  session: 'قرار بعدی در دفتر رشد ثبت شد.',
  profile: 'شرایط فروشگاه ذخیره شد.',
  zeroWeek: 'وضعیت هفته‌های بدون فروش به‌روز شد.',
  todayLimits: 'محدودیت‌های امروز به‌روز شد.',
  resetWork: 'یادگیری این روش از نو شروع می‌شود. سوابق مرور حفظ شد.',
  start: 'برنامه شروع شد. پیشرفت را از همین‌جا ثبت کن.',
  check: 'پیشرفت ثبت شد.',
  review: 'نتیجه در سوابق ذخیره شد.',
  ask: 'پرسش برای مربی ثبت شد.',
  revoke: 'دسترسی به درخواست لغو شد.',
};
export default async function Growth({ searchParams }: { searchParams: Promise<{ done?: string }> }) {
  const c = await getSessionClaims('/growth');
  if (c?.seller_role !== 'owner') redirect('/');
  const today = businessToday();
  const data = await withTenant(c, async (db) => {
    const j = await readJournal(db);
    if (!j) return null;
    const context=await growthContext(db,j);
    const plan=await installed(db)?await currentPlan(db,today):null;
    const facts=plan&&context.snapshot.asOf===today?(await progress(db,plan.id)).facts:null;
    const cap=context.snapshot.asOf===today&&await hubReady(db)?await capacityFor(db,today,await storeGoal(db,today)):null;
const acquisition=plan&&facts&&cap?acquisitionCoach(plan.spec,facts,plan.days,plan.reach,plan.spent,cap):null;
    const hub=context.snapshot.asOf===today&&await hubReady(db)?await hubSummary(db,today,acquisition?.outstanding??null):null;
    const appointment=(await db.query("select answers->>'nextMeeting' as day,answers->>'nextTime' as clock,answers->>'nextChannel' as channel from public.store_interviews where seller_id=app.current_seller_id() order by started desc,id desc limit 1")).rows[0];
    return {j,appointment,priority:cap?await growthFocus(db,today,context.adaptive,cap,acquisition?.action??null):null,acquisition,hub,pipeline:cap?await pipeline(db,today,cap.active?.ends??context.activeGoal.month_end):null,market:hub&&cap&&!cap.covered&&!cap.waiting&&!cap.hold?insight(await opportunities(db)):null,balance:hub&&!acquisition?cap:null,pulse:displayPulse(await readPulse(db,j),j,context.activeGoal),shared:await cases(db,"owner"),...context};
  });
  if (!data)
    return (
      <main className="shell">
        <h1>مسیر رشد من</h1>
        <p>برای فعال‌سازی، مدیر سرور باید به‌روزرسانی پایگاه داده کوچینگ را نصب کند.</p>
        <Link href="/">امروز</Link>
      </main>
    );
  const { j, snapshot: s, diagnosis: d } = data;
  const { active: a, history: h, profile: p } = j;
  const fields = { store: c.seller_id, revision: j.revision };
  const { plan, findings, steps, reason } = data;
  const last = h[0];
  const msg = (await searchParams).done ?? '';
  const total = h.filter((x) => x.done === x.target).length;
  const focus = Object.keys(tracks).filter((k) => p.skills?.[k] === 1);
  const reminder = a ? schedule(a, today) : null;
  const memory =
    plan.choice === 'records' && findings[0].focus === 'records'
      ? {}
      : Object.fromEntries(
          h.filter((x) => x.metric).map((x) => [x.focus + '-' + x.metric, learn(h, x.focus, x.metric!)]),
        );
  return (
    <main className={'shell ' + css.root}>
      <header className="topbar">
        <div>
          <h1>مسیر رشد من</h1>
          <span className="muted">کیمیاگر · {faDate(today)}</span>
        </div>
        <Link className="btn" href="/">
          امروز
        </Link>
      </header>
      <Brief claims={c}/>
      <Link href="/decisions" className="btn">پیشنهادهای گروه‌های مشتری و تأییدها</Link>
      {data.priority&&<Focus data={data.priority}/>}
      <Link href="#human">مشورت با مربی</Link>
      <details className="card card-body"><summary>وضعیت فروش و جذب مشتری</summary>
      <Adaptive m={data.adaptive} p={data.pipeline??undefined} gap={data.priority?.trial&&!data.priority.trial.expired?data.priority.trial.gap:null} />
      <PulseCard value={data.pulse} coach={!!j.coaches.length}/>
      <section className="card card-body">
        {data.balance&&<Priority info={data.balance}/>}{data.acquisition && <><strong>اقدام جذب امروز</strong><p>{data.acquisition.action}</p><p>{data.acquisition.gaps}</p>{data.acquisition.action!==data.acquisition.forecast&&<p>{data.acquisition.forecast}</p>}</>}
        {data.market&&<p>{data.market}</p>}{data.hub&&<p> <Link href="/acquisition/hub">مرکز جذب تا خرید اول</Link> · <Link href="/acquisition/outreach">یافتن مخاطب تازه</Link></p>}
        <Link href="/acquisition/plan">{data.acquisition?'پیگیری برنامه جذب و خرید اول':'تبدیل سهم هدف فروش به برنامه جذب مشتری'}</Link>
      </section>
      </details>
      {s.pace&&<p className="notice">مبنای برنامه · {faInt(s.pace.horizon)} ماهه تا {faDate(s.pace.end)} · <Link href="/goal">{s.pace.choiceVersion?'انتخاب مالک، نسخه '+s.pace.choiceVersion:'انتخاب هدف اصلی'}</Link></p>}
      {Object.entries(a?.groups??{}).map(([k,g])=>g.allocation&&<details key={k} className="card card-body" open>
        <summary>پایلوت {a?.portfolio?.rows.find(r=>r.key===k)?.title} تا {faDate(a!.due)}</summary>
        <p>کدهای اولیه را جابه‌جا نکن. فقط با گروه اجرا اقدام توافق‌شده را انجام بده. خرید همه افراد طبق تخصیص اولیه سنجیده می‌شود.</p>
        <b>گروه اجرا</b><p dir="ltr" style={{overflowWrap:'anywhere'}}>{g.allocation.slice(0,g.allocation.length/2).join(', ')}</p>
        <b>گروه مقایسه</b><p dir="ltr" style={{overflowWrap:'anywhere'}}>{g.allocation.slice(g.allocation.length/2).join(', ')}</p>
        <p>حداقل سود ارزشمند {faInt(g.minimum!)} تومان. پس از پایان هفته هزینه، زمان و هر عامل هم‌زمان را ثبت کن.</p>
      </details>)}
      {Object.hasOwn(messages, msg) && (
        <p role="status" className="notice">
          {messages[msg]}
        </p>
      )}
      <details className="card card-body"><summary>گزارش فروش و دلیل انتخاب کارها</summary><section className={css.top}>
        <div className={css.row}>
          <h2>{a ? tracks[a.focus][0] : 'تمرکز پیشنهادی · ' + tracks[plan.choice][0]}</h2>
          <Link href="/goal">هدف درآمد و سود ←</Link>
        </div>
        <div className={css.grid}>
          <div className={css.tile}>
            درآمد کالا · {s.name}
            <strong>{toman(s.actual)}</strong>
            {s.target ? 'از هدف ' + toman(s.target) : <Link href="/goal">هدف درآمد را تعیین کن</Link>}
          </div>
          <div className={css.tile}>
            سود دوره<strong>{toman(s.profit)}</strong>
            {s.profitGoal ? 'از هدف ' + toman(s.profitGoal) : 'هدف سود تعیین نشده'}
          </div>
          <div className={css.tile}>
            {s.shortfall == null ? 'فاکتور در ۷ روز اخیر' : 'فاصله تا سهم برنامه درآمد'}
            <strong>{s.shortfall == null ? faInt(s.orders) + ' فاکتور' : toman(s.shortfall)}</strong>تا پایان{' '}
            {faDate(s.asOf)}
          </div>
        </div>
        {s.asOf !== today && (
          <p className="notice">
            تاریخ تحلیل با امروز فرق دارد. موعد برنامه بر اساس امروز در تهران محاسبه می‌شود.
          </p>
        )}
        <details>
          <summary>چه چیزی در فروشگاه تغییر کرده است؟</summary>
          <p>{d.why}</p>
          <small>
            ۷ روز منتهی به تاریخ تحلیل با میانگین ۱۲ هفته قبل مقایسه شده است. متوسط فاکتور از مبلغ کل و هدف
            درآمد از مبلغ کالا پس از تخفیف محاسبه می‌شود. ناقص بودن ثبت، تعطیلی و تغییر قیمت را هم بررسی کن.
          </small>
        </details>
      </section>
      <Cycle data={data} today={today} />
      <Strategy data={data} today={today} store={fields.store}/>
      <ActionBoard data={data} {...fields} today={today} />
      <Scorecard j={j} today={today} />
      <Reasons roots={data.roots} date={s.asOf} />
      </details><TodayLimits
        key={j.revision}
        {...fields}
        today={today}
        current={p.todayLimits?.date === today ? p.todayLimits.value : {}}
        summary={describe(constraints(p, today))}
      />
      <details className="card card-body"><summary>برنامه کامل، تجربه‌های قبلی و تنظیمات رشد</summary><DailyTarget data={data} today={today} store={fields.store} />
      <details className="card card-body" id="store-memory">
        <summary>مربی از این فروشگاه چه یاد گرفته است؟</summary>
        <p>
          برای هر روش تا ۱۲ روز از ۹۰ روز اخیر را بررسی می‌کنیم. خرید مرتبط به‌تنهایی اثر اقدام را ثابت
          نمی‌کند. تصمیم توقف تا بازبینی تو می‌ماند.
        </p>
        {!data.learned.rows.length && <p>با بستن اولین برنامه تماس یا فروش مکمل، درس آن اینجا می‌آید.</p>}
        {data.learned.rows.map((r) => (
          <div key={r.key} className={css.tile}>
            <b>
              {work[r.key].title} · {faDate(r.last)}
            </b>
            <p>{r.message}</p>
            <p>یادداشت مدیر · {r.lesson}</p>
            <details>
              <summary>بازبینی و شروع دوباره این روش</summary>
              <form className={css.form} action={saveGrowth}>
                <Hidden {...fields} op="resetWork" />
                <input type="hidden" name="channel" value={r.key} />
                <label>
                  خلاصه و توقف خودکار این روش پاک می‌شود. سوابق و مرورهای هفتگی باقی می‌مانند.
                  <select name="confirm" required defaultValue="">
                    <option value="">انتخاب کن</option>
                    <option value="yes">روش را بررسی کردم</option>
                  </select>
                </label>
                <Submit label="شروع یادگیری دوباره" />
              </form>
            </details>
          </div>
        ))}
        <p className={css.tip}>{personalPrompt(p, a?.focus ?? plan.choice)}</p>
      </details>
      <section className={'card card-body ' + css.group}>
        <h2>{a ? 'نشانه‌های تازه فروشگاه' : 'چرا این پیشنهاد؟'}</h2>
        <p>{a ? findings[0].value : reason}</p>
        <details>
          <summary>بررسی شواهد و راه‌های دیگر · {faInt(findings.length)} نشانه</summary>
          <div className={css.grid}>
            {findings.map((f, i) => (
              <div key={i} className={css.tile}>
                <strong>{f.source}</strong>
                <p>{f.value}</p>
                <p>{f.question}</p>
                <Link href={f.href}>بررسی گزارش ←</Link>
              </div>
            ))}
          </div>
          <small>
            اولویت بررسی با کیفیت ثبت است. سپس فاصله درآمد، هزینه، کمبود کالا و اجرای برنامه بررسی می‌شود.
            ترتیب پیشنهادها قاعده‌محور است و رابطه علّی را اثبات نمی‌کند.
          </small>
        </details>
        {steps.length > 0 && (
          <details id="goal-options">
            <summary>گزینه‌های هدف فروشگاه · {faInt(steps.length)} راه قابل بررسی</summary>
            <p>
              ابتدا راه‌های هم‌راستا با تمرکز پیشنهادی جلسه و وقت روزانه را ببین. قبل از هر اقدامی هزینه و
              موجودی را کنترل کن.
            </p>
            {steps.map((t, i) => (
              <details key={i} className={css.entry}>
                <summary>{t.title}</summary>
                <p>{t.why}</p>
                <p>
                  {t.basis} {t.minutes > 0 ? ' · حدود ' + faInt(t.minutes) + ' دقیقه' : ''}{' '}
                  {!t.fits ? ' · بیش از زمان روزانه' : ''}
                </p>
                <Link href={t.href}>{tracks[t.focus][0]} · بررسی ابزار ←</Link>
              </details>
            ))}
          </details>
        )}
      </section>
      <details className="card card-body" key={'profile' + j.revision}>
        <summary>
          شرایط من و خودارزیابی مدیریت{' '}
          {p.minutes ? ' · روزانه ' + faInt(p.minutes) + ' دقیقه' : ' · تنظیم پیشنهادها'}
        </summary>
        <form action={saveGrowth} className={css.form}>
          <Hidden {...fields} op="profile" />
          <div className={css.grid}>
            <label>
              صنف برای پیشنهادهای مربی
              <select name="sector" defaultValue={p.sector}>
                {Object.entries(sectors).map(([k, [v]]) => (
                  <option key={k} value={k}>
                    {v}
                  </option>
                ))}
              </select>
            </label>
            <label>
              کل وقت آزاد تیم برای اقدام روزانه (دقیقه)
              <input inputMode="numeric" name="minutes" required defaultValue={p.minutes ?? 15} />
            </label>
            <label>
              تعداد افراد با خودم
              <input name="team" inputMode="numeric" required defaultValue={p.team ?? 1} />
            </label>
            <label>
              بودجه آزمایش (تومان)
              <input name="budget" inputMode="numeric" defaultValue={p.budget ?? ''} placeholder="اختیاری" />
            </label>
          </div>
          <ResourceFields profile={p} />
          <label>
            شش ماه دیگر چه تغییری می‌خواهم؟
            <input name="vision" defaultValue={p.vision} maxLength={300} />
          </label>
          <label>
            محدودیت اصلی من
            <input name="constraint" defaultValue={p.constraint} maxLength={300} />
            <small>
              مثلاً «امکان تماس ندارم». محدودیت روشن تا ویرایش این متن باقی می‌ماند. برای محدودیت فقط یک روز از
              بخش محدودیت امروز استفاده کن.
            </small>
            {p.constraint && parseLimits(p.constraint).question ? (
              <small>
                {parseLimits(p.constraint).question} تا اصلاح یادداشت از مبلغ مبهم استفاده نمی‌شود.
              </small>
            ) : (
              p.constraint && (
                <small>
                  اثر یادداشت ذخیره‌شده بر برنامه ·{' '}
                  {p.noteLimits?.date && p.noteLimits.date !== today
                    ? 'پایان یافته'
                    : p.noteLimits
                      ? describe(p.noteLimits.value)
                      : 'فقط یادداشت است. برای اعمال، زمان و هزینه را عددی وارد کن.'}
                </small>
              )
            )}
          </label>
          <details>
            <summary>خودارزیابی مهارت‌ها</summary>
            <p>
              برای هر حوزه نزدیک‌ترین رفتار به کار واقعی خودت را انتخاب کن. این ارزیابی شخصی است و امتیاز
              اعتبارسنجی‌شده ندارد.
            </p>
            <div className={css.grid}>
              {Object.entries(tracks).map(([k, [name]]) => (
                <label key={k}>
                  {name}
                  <select name={'skill_' + k} defaultValue={p.skills?.[k] ?? 0}>
                    {levels.map((l, i) => (
                      <option key={l} value={i}>
                        {l}
                      </option>
                    ))}
                  </select>
                </label>
              ))}
            </div>
          </details>
          <Submit label="ذخیره شرایط و تنظیم برنامه" />
        </form>
      </details>
      <PathCard key={'path' + j.revision} j={j} current={data.pathCurrent} store={fields.store} />
      </details>{!a ? (
        <details className={'card card-body ' + css.group}>
          <summary>شروع یک برنامه رشد با مربی</summary>
          <p>
            {s.shortfall == null
              ? 'می‌توانی ابتدا یک آزمایش کوچک تعریف کنی و بعد هدف درآمد فروشگاه را ثبت کنی.'
              : s.shortfall > 0
                ? 'کدام اقدام می‌تواند فاصله درآمد را کمتر کند، بدون اینکه سود آسیب ببیند؟'
                : 'برای حفظ روند درآمد و مراقبت از سود، چه کار را تکرار می‌کنی؟'}
          </p>
          {p.vision && <p>چشم‌انداز من · {p.vision}</p>}
          {p.constraint && <p>محدودیت فعلی · {p.constraint}</p>}
          {focus.length > 0 && (
            <p>
              برای منظم‌تر شدن ثبت، با یکی از این حوزه‌ها شروع کن ·{' '}
              {focus.map((k) => tracks[k][0]).join('، ')}
            </p>
          )}
          {last && (
            <div className={css.tip}>
              درس جلسه قبل · {last.review.lesson}
              {last.review.impact && (
                <p>
                  {last.review.impact.message}
                  {last.review.impact.kind === 'history'
                    ? ' این تغییر فروشگاه را نمی‌توان به تنهایی به اقدام نسبت داد.'
                    : ''}
                </p>
              )}
              <br />
              {decisions[last.review.decision]}
              {data.reconsider && (
                <p>
                  انتخاب تو حفظ شد. برای پیشنهاد بعدی، شواهد ادامه این روش هنوز کافی نیست.{' '}
                  {reviewAdvice(last, last.review).question}
                </p>
              )}
              {plan.adapted ? ' · این بار یک جزء از روش قبلی را تغییر بده.' : ''}
            </div>
          )}
          {plan.repeated && <p>مانع تکراری در جلسات اخیر · {barriers[plan.repeated][0]}</p>}
          <div id="commit" />
          <Session
            key={j.revision}
            {...fields}
            {...plan}
            allocation={data.day?.pace.date === today ? data.day.lines[0] : undefined}
            roots={data.roots}
            suggestions={steps}
            findings={findings}
            snapshot={s}
            path={p.path}
            memory={memory}
            today={today}
            why={d.why}
            minutes={data.day?.limits.minutes ?? p.minutes}
            tip={
              plan.tip +
              (p.budget === 0 ? ' این بار بدون خرید و تبلیغ پولی آزمایش کن.' : '') +
              (p.team === 1 ? ' کاری انتخاب کن که خودت به‌تنهایی تمام کنی.' : '')
            }
          />
        </details>
      ) : (
        <section id="commit" className={'card card-body ' + css.group} key={j.revision}>
          {a.experiment?.design &&
            today >= a.experiment.start &&
            today <= plusDays(a.experiment.start, 27) &&
            (a.experiment.log?.[today] ? (
              <p>ثبت روش امروز · {a.experiment.log[today] === 'yes' ? 'طبق تقویم' : 'تفاوت با تقویم'}</p>
            ) : (
              <form action={saveGrowth} className={css.form}>
                <Hidden {...fields} op="verifyMethod" />
                <input type="hidden" name="day" value={today} />
                <label>
                  در پایان روز · آیا امروز فقط «
                  {a.experiment.extra.includes(today) ? 'روش تازه' : 'روال معمول'}» را اجرا کردی؟ ثبت امروز یک
                  بار انجام می‌شود.
                  <select required name="followed" defaultValue="">
                    <option value="">انتخاب کن</option>
                    <option value="yes">بله</option>
                    <option value="no">خیر، انحراف داشتیم</option>
                  </select>
                </label>
                <Submit label="ثبت اجرای روش امروز" />
              </form>
            ))}
          <div className={css.row}>
            <h2>کاری که قرار شد انجام بدهم · {periods[a.period][0]}</h2>
            <strong>
              {faInt(a.done)} از {faInt(a.target)} {a.unit}
            </strong>
          </div>
          <Forecast a={a} />
          <progress aria-label="اجرای تعهد" value={a.done} max={a.target} />
          {a.events != null && !a.bundle && (
            <p>
              شمارش خودکار · {faInt(a.events)} رکورد بین شروع و موعد برنامه تا این لحظه. نوار پیشرفت در حد
              تعهد متوقف می‌شود.
            </p>
          )}
          <div className={css.grid}>
            {milestones(a, today).map((m) => (
              <div key={m.label} className={css.tile}>
                <b>
                  {m.label} · {faDate(m.end)}
                </b>
                <strong>
                  {faInt(m.left)} {a.unit} مانده
                </strong>
                <small>هدف تجمعی {faInt(m.target)}</small>
              </div>
            ))}
          </div>
          <p>نتیجه مورد انتظار · {a.expect}</p>
          {data.finalDay && <p className={css.tip}>{data.finalDay.text}</p>}
          <Evidence
            a={a}
            result={data.proof}
            today={today}
            updated={data.roots.find((v) => v.id === a.origin?.id)}
          />
          <ProgressAgainstGoal a={a} current={s.pace} />
          <Study a={a} s={s} />
          {a.baseline.target !== s.target || a.baseline.end !== s.end ? (
            <p className="notice">
              هدف فعال یا دوره آن تغییر کرده است. تناسب این اقدام با هدف جدید را مرور کن.
            </p>
          ) : null}
          <p>
            {a.action} · {a.responsible} · تا {faDate(a.due)}
          </p>
          <p className={css.tip}>{nextStep(a, today)}</p>
          <p>اطمینان در شروع · {faInt(a.confidence)} از ۱۰</p>
          <p>
            زمان شروع · {a.trigger}
            <br />
            برنامه جایگزین · {a.fallback}
          </p>
          <Link href={(a.counter && counters[a.counter]?.[3]) || tracks[a.focus][3]}>
            رفتن به ابزار اجرا ←
          </Link>
          {reminder && (
            <p>
              <b>{reminder.label}</b> · {faDate(reminder.date)}
            </p>
          )}
          <Followup
            draft={data.pulse?.draft} check={data.pulse?.check}
            strategy={data.pulse?.strategy} suggestedBarrier={data.pulse?.suggestedBarrier}
            {...fields}
            today={today}
            deadline={a.due}
            seen={a.checks.map((v) => v.barrier)}
            prior={a.checks.find((v) => v.session)?.session}
            due={
              !!data.pulse?.draft || reminder?.kind === 'appointment' || reminder?.kind === 'monthly' || reminder?.kind === 'weekly'
            }
          />
          <Check
            automatic={a.events != null}
            prompt={reflection(a, today)}
            {...fields}
            done={a.done}
            target={a.target}
          />
          {a.checks.length > 0 && (
            <details>
              <summary>پیگیری‌های اخیر</summary>
              {a.checks.map((v, i) => (
                <p key={i}>
                  {faDate(v.day)} · {faInt(v.done)} {a.unit} · {barriers[v.barrier][0]} {v.note}{' '}
                  {v.session && (
                    <span>
                      {' '}
                      {v.session.previous &&
                        ' · نتیجه قرار قبلی «' + followupOutcomes[v.session.previous] + '»'}
                      {v.session.due && ' · موعد ' + faDate(v.session.due)} · تجربه {v.session.exception} ·
                      اطمینان {faInt(v.session.confidence)} از ۱۰
                    </span>
                  )}
                </p>
              ))}
            </details>
          )}
          <details id="pulse-review" open={a.done === a.target || today >= a.due}>
            <summary>مرور نتیجه و بستن برنامه</summary>
            <p>برداشت اولیه · {a.reality}</p>
            <p>انتظار من · {a.expect}</p>
            <Result a={a} end={data.assessment} />
            <Comparison start={a.baseline} end={s} />
            <form className={css.form} action={saveGrowth}>
              <Hidden {...fields} op="review" />
              {data.campaignsInPlan.length > 0 && (
                <>
                  <details>
                    <summary>نتایج کمپین‌های شروع‌شده در برنامه</summary>
                    {data.campaignsInPlan.map((c) => (
                      <CampaignCard key={c.id} c={c} />
                    ))}
                  </details>
                </>
              )}
              {a.experiment && (
                <label>
                  آیا روش تازه فقط در روزهای تعیین‌شده اجرا شد، هزینه هر بار ثابت بود و اثر به روز بعد منتقل
                  نشد؟
                  <select name="adhered" defaultValue="unknown">
                    <option value="unknown">خیر یا مطمئن نیستم</option>
                    <option value="yes">بله، شرایط را بررسی و تأیید کردم</option>
                  </select>
                  <small>
                    بدون این تأیید، نتیجه نامشخص می‌ماند. تغییر قیمت، تعطیلی و رویدادهای خاص را در عوامل
                    هم‌زمان بنویس.
                  </small>
                </label>
              )}
              {!a.experiment && !a.portfolio && (
                <label>
                  از شروع کار تا دیروز چقدر اضافه خرج کردی؟ (تومان)
                  <input name="periodCost" inputMode="numeric" placeholder="اگر بدون هزینه بود صفر بنویس" />
                  <small>کل مبلغ شامل هزینه اجزاست. هزینه و زمان را دوباره به ارقام جزء اضافه نکن.</small>
                </label>
              )}
              {!a.experiment && !a.portfolio && (!!a.minuteValue || !!a.assignment) && (
                <label>
                  از شروع کار تا دیروز چقدر وقت اضافه گذاشتی؟ (دقیقه)
                  <input name="periodMinutes" inputMode="numeric" />
                  <small>اگر هزینه یا زمان مشخص نیست، سود اقتصادی دوره محاسبه نمی‌شود.</small>
                </label>
              )}
              {a.portfolio && (
                <details>
                  <summary>هزینه و وقتی که هر روز گذاشتی</summary>
                  <small>برای روزهایی که کار کردی، مبلغ و زمان را بنویس. اگر هزینه‌ای نداشتی صفر بگذار.</small>
                  <label><input type="checkbox" name="sumDays" value="yes" />همه روزهای کار را نوشتم. کیمیا خودش جمع بزند.</label>
                  <small>در این حالت لازم نیست جمع کل هفته را دوباره وارد کنی.</small>
                  {[...new Set([...Array.from({ length: 7 }, (_, i) => plusDays(a.started, i)), today])].filter(day => day <= today).map(day => (
                    <div key={day} className={css.grid}>
                      <label>{faDate(day)} · هزینه (تومان)<input name={'cash_' + day} inputMode="numeric" /></label>
                      <label>{faDate(day)} · زمان (دقیقه)<input name={'minutes_' + day} inputMode="numeric" /></label>
                    </div>
                  ))}
                </details>
              )}
              <PracticeReview a={a} />
              <ComponentFields plan={a} />
              <Debrief plan={assessmentBasis(a)} end={data.assessment} campaigns={data.campaignsInPlan} />
              <label>
                چه آموختی و دفعه بعد چه می‌کنی؟
                <textarea name="lesson" minLength={3} maxLength={500} required />
              </label>
              <label>
                کدام فرض یا قاعده کاری‌ات را با دیدن نتیجه تغییر می‌دهی؟
                <textarea
                  name="reflection"
                  maxLength={300}
                  placeholder="مثلاً مانع اصلی زمان ارائه پیشنهاد بود، نه قیمت کالا."
                />
              </label>
              {a.bundle?.map((l) => (
                <label key={l.key}>
                  تصمیم درباره {work[l.key].title}
                  <select name={'decision_' + l.key} required defaultValue="">
                    <option value="">جداگانه انتخاب کن</option>
                    {Object.entries(decisions).map(([v, label]) => (
                      <option key={v} value={v}>
                        {label}
                      </option>
                    ))}
                  </select>
                </label>
              ))}
              <label>
                تصمیم من برای برنامه بعد
                <select name="decision" required defaultValue="">
                  <option value="" disabled>
                    انتخاب کن
                  </option>
                  {Object.entries(decisions).map(([k, v]) => (
                    <option key={k} value={k}>
                      {v}
                    </option>
                  ))}
                </select>
              </label>
              <small>
                {a.portfolio ? (
                  'با بستن برنامه، فقط اقدام‌های علامت‌خورده کامل ثبت می‌شوند.'
                ) : (
                  <>
                    با بستن برنامه، آخرین پیشرفت ثبت‌شده ({faInt(a.done)} از {faInt(a.target)}) در سوابق
                    می‌ماند.
                  </>
                )}
                شروع دوره بعد با انتخاب خودت است.
              </small>
              <Submit label="ثبت نتیجه و پایان دوره" />
            </form>
          </details>
        </section>
      )}
      <details
        className="card card-body"
        id="human"
        open={!!j.coaches.length || data.pulse?.support || msg === 'ask' || msg === 'revoke' || j.requests.some((q) => q.reply && !q.revoked)}
      >
        <summary>
          مربی من · {j.coaches.map(x=>x.name).join('، ')||'در انتظار تخصیص'} · {faInt(j.requests.filter((q) => q.reply && !q.revoked).length)} پاسخ
        </summary>
        <p>
          {data.appointment?.day && data.appointment.day>=today?<strong>قرار بعدی · {faDate(data.appointment.day)} ساعت {data.appointment.clock} تهران · {data.appointment.channel==='visit'?'حضوری':data.appointment.channel==='online'?'آنلاین با ابزار بیرونی':'تلفنی'}</strong>:'قرار آینده ثبت نشده است.'}
          <br/><Link href="/care">ارزیابی، درخواست تغییر مربی یا تماس با سرپرست</Link> · <Link href="/billing#term">کارنامه دوره</Link></p>
          <p>در ابتدا فقط متن پرسش به مربی منتخب می‌رسد. پس از پاسخ، می‌توانی پیگیری تعهد فعال را هم به او بسپاری. یادداشت‌ها و سوابق خصوصی‌اند. اطلاعات شناسایی مشتریان را ننویس.
        </p>
        {j.coaches.length ? (
          <form className={css.form} action={saveGrowth}>
            <Hidden {...fields} op="ask" />
            <label>
              مربی فعال
              <select name="id">
                {j.coaches.map((x) => (
                  <option key={x.id} value={x.id}>
                    {x.name}
                  </option>
                ))}
              </select>
            </label>
            <AskCoach
              draft={
                a
                  ? 'برای ' +
                    tracks[a.focus][0] +
                    ' این اقدام را انتخاب کرده‌ام «' +
                    a.action +
                    '». تا اینجا ' +
                    faInt(a.done) +
                    ' از ' +
                    faInt(a.target) +
                    ' ' +
                    a.unit +
                    ' انجام شده است. انتظار داشتم ' +
                    a.expect +
                    ' . برای آزمودن علت چه چیزی را بررسی کنم؟'
                  : ''
              }
            />
            <Submit label="ارسال همین پرسش به مربی" />
          </form>
        ) : (
          <p>
            فعلاً مربی فعال برای این فروشگاه در دسترس نیست. <Link href="/care">ارتباط با تیم مربیان</Link>
          </p>
        )}
        {data.shared?.filter(x=>!j.requests.some(q=>q.id===x.id)).map(x=>
          <form key={x.id} action={saveGrowth}>
            <Hidden {...fields} op="revoke" /><input type="hidden" name="id" value={x.id}/>
            <button className="btn">لغو دسترسی تیم به تعهد با موعد {faDate(x.due)} · {x.id.slice(0,6)}</button>
          </form>)}
        {j.requests.map((q) => (
          <div key={q.id} className={css.entry}>
            <strong>
              {q.name} · {faDate(q.sent)}
            </strong>
            <p>{q.question}</p>
            <p>{q.reply ?? (q.revoked ? 'درخواست بسته شد' : 'در انتظار پاسخ')}</p>
             {!q.revoked && q.reply && data.shared && (data.shared.some(x=>x.id===q.id)
             ? <p>پیگیری این تعهد با مربی به اشتراک گذاشته شده است.</p>
             : a && !data.shared.some(x=>!x.finished) && <Share id={q.id} {...fields}/>)}
            {!q.revoked && (
              <form action={saveGrowth}>
                <Hidden {...fields} op="revoke" />
                <input type="hidden" name="id" value={q.id} />
                <button className="btn">{q.reply?'لغو دسترسی مربی و تیم':'لغو درخواست'}</button>
              </form>
            )}
          </div>
        ))}
      </details>
      <details className="card card-body">
        <summary>عادت‌های مدیریتی من در عمل</summary>
        <p>
          این گزارش از دوره‌های بسته‌شده ساخته می‌شود. خودارزیابی جداست. این اعداد کیفیت مدیریت یا مهارت واقعی
          را تأیید نمی‌کنند.
        </p>
        <div className={css.grid}>
          {Object.entries(tracks).map(([k, t]) => {
            const m = managerPractice(h, k);
            return (
              <div className={css.tile} key={k}>
                <strong>{t[0]}</strong>
                <p>خودارزیابی · {levels[p.skills?.[k] ?? 0]}</p>
                <p>
                  {faInt(m.cycles)} دوره · {faInt(m.checks)} با پیگیری · {faInt(m.tested)} با مرور فرضیه
                </p>
                <b>{['بدون سابقه', 'شروع تمرین', 'پیگیری تکرارشده', 'بازنگری تکرارشده'][m.level]}</b>
                <p>{m.advice}</p>
              </div>
            );
          })}
        </div>
      </details>
      <Practice history={h} />
      <details className="card card-body">
        <summary>
          سوابق رشد · {faInt(total)} تعهد کامل از {faInt(h.length)} دوره اخیر
        </summary>
        {!h.length && <p>پس از اولین مرور، نتیجه و درس‌های دوره اینجا می‌مانند.</p>}
        {h.map((x, i) => (
          <details className={css.entry} key={i}>
            <summary>
              {tracks[x.focus][0]} · {faDate(x.closed)} · {decisions[x.review.decision]}
            </summary>
            <p>
              {x.action} · {faInt(x.done)} از {faInt(x.target)} {x.unit}
            </p>
            <p>{x.reality}</p>
            {x.review.components?.length ? (
              <p style={{ whiteSpace: 'pre-line' }}>{componentSummary(x)}</p>
            ) : null}
            {x.review.actualMinutes != null && (
              <p>
                زمان واقعی هفته پایانی · {faInt(x.review.actualMinutes)} دقیقه، ارزش زمان{' '}
                {faInt(x.review.actualMinutes * (x.minuteValue ?? 0))} تومان
              </p>
            )}
            <p>انتظار · {x.expect}</p>
            <p>
              ارزیابی مالک ·{' '}
              {(
                { unknown: 'شواهد ناکافی', partial: 'تحقق جزئی', miss: 'محقق نشد', met: 'محقق شد' } as Record<
                  string,
                  string
                >
              )[x.review.outcome] ?? 'ثبت نشده'}
            </p>
            <p className={css.tip}>{x.review.lesson}</p>
            {x.practice && (
              <p>
                تمرین {habits[x.practice.key][0]} ·{' '}
                {practiceResults[x.review.practiceResult as keyof typeof practiceResults] ?? 'بررسی نشده'}{' '}
                {x.review.practiceProof} {x.review.nextPractice && ' · قرار بعدی ' + x.review.nextPractice}
              </p>
            )}
            {x.bundle?.map(
              (l) =>
                x.review.decisions?.[l.key] && (
                  <p key={l.key}>
                    {work[l.key].title} · {decisions[x.review.decisions[l.key]!]}
                  </p>
                ),
            )}
            {x.review.finalDay && <p>{x.review.finalDay.text}</p>}
            <Evidence a={x} result={x.review} updated={x.review.revisedCause} />
            <ProgressAgainstGoal a={x} current={x.review.result.pace} />
            <Study a={x} s={x.review.result} />
            {x.forecastRecord && (
              <>
                <Forecast a={x} />
                <p>{forecastText(x)}</p>
              </>
            )}
            <Result a={x} end={x.review.observation} />
            {x.review.observation && reviewAdvice(x, x.review).change != null && (
              <p>اختلاف سود اقتصادی با مبنای مقایسه · {faInt(reviewAdvice(x, x.review).change!)} تومان</p>
            )}
            {x.review.extraCost != null && <p>هزینه اضافه اعلام‌شده · {faInt(x.review.extraCost)} تومان</p>}
            {x.review.observation && <p className={css.tip}>{reviewAdvice(x, x.review).question}</p>}
            {x.review.disrupted && <p>عامل هم‌زمان · {x.review.disrupted}</p>}
            {x.review.campaign && <CampaignCard c={x.review.campaign} />}
            {x.review.reflection && <p>بازنگری فرض · {x.review.reflection}</p>}
            {x.review.events != null && !x.bundle && (
              <p>تعداد رکوردها در زمان مرور · {faInt(x.review.events)}</p>
            )}
            <Comparison start={x.baseline} end={x.review.result} />
            {x.checks.map((v, k) => (
              <p key={k}>
                {faDate(v.day)} · {barriers[v.barrier][0]} {v.note}{' '}
                {v.session && (
                  <span>
                    {' '}
                    {v.session.previous &&
                      ' · نتیجه قرار قبلی «' + followupOutcomes[v.session.previous] + '»'}
                    {v.session.due && ' · موعد ' + faDate(v.session.due)} · تجربه {v.session.exception} ·
                    اطمینان {faInt(v.session.confidence)} از ۱۰
                  </span>
                )}
              </p>
            ))}
          </details>
        ))}
      </details>
      <p className="muted">
        تصمیم‌ها نزد مالک حساب می‌مانند. کیمیاگر این برنامه را با قواعد داخلی فروشگاه پیشنهاد می‌کند.{' '}
        <Link href="/assistant">از کیمیاگر بپرس</Link>
      </p>
    </main>
  );
}
