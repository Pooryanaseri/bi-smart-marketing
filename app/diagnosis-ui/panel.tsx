import {labels as confidenceLabels,guidance as confidenceAdvice} from '@/modules/kpi/confidence';
import {RealGrowth} from '../real-growth';
import { FilterLink } from '../filter-link';
import { Picker } from './picker';
import { catalog, type Key } from '@/modules/support/topics';
import { causes, trials } from '@/modules/support/causes';
import { hasVotes, lockCase } from '@/modules/support/confirmation';
import type { PoolClient } from 'pg';
import { choices } from '@/modules/support/options';
import { guideFor } from '@/modules/support/industry-guides';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faToman } from '@/lib/format';
import { claimsFor, mySupportStores } from '@/modules/support';
import { reviewEvidence } from '@/modules/support/diagnosis-review';
import { findings } from '@/modules/support/findings';
import {
  fields,
  impact,
  stages,
  topics,
  levels,
  readFinding,
  classify,
  type Entry,
  type priority,
} from '@/modules/support/finding';
import { Editor } from './editor';
import css from './intake.module.css';

export const ownerPath = '/growth/diagnosis';
const coachPath = '/support/diagnosis';
function path(store: string, coach: boolean) {
  return coach ? coachPath + '?store=' + encodeURIComponent(store) : ownerPath;
}
async function industryFor(db: PoolClient) {
  return (
    await db.query(
      "select coalesce(b.industry_key,s.industry,'other') k from public.sellers s left join public.business_profiles b on b.seller_id=s.id where s.id=app.current_seller_id()",
    )
  ).rows[0]?.k;
}

function desiredResult(k: Key) {
  const increase: Key[] = [
    'reach',
    'convert',
    'basket',
    'sales',
    'ads',
    'return',
    'social',
    'web',
    'margin',
    'hiring',
    'direction',
    'team',
  ];
  return (increase.includes(k) ? 'افزایش ' : 'کاهش ') + trials[k][1];
}
async function record(
  store: string,
  coach: boolean,
  actor: string,
  signal: string,
  example: string,
  _old: string,
  f: FormData,
) {
  'use server';
  const c = await getSessionClaims(coach ? '/support' : '/growth');
  if (
    !c ||
    c.sub !== actor ||
    c.seller_role !== (coach ? 'support' : 'owner') ||
    (!coach && store !== c.seller_id)
  )
    return 'حساب تغییر کرده است.';
  const k = String(f.get('topic')) as Key;
  if (!Object.hasOwn(catalog, k)) return 'موضوع را انتخاب کنید.';
  try {
    const error = await withTenant(coach ? claimsFor(c, store) : c, async (db) => {
      await lockCase(db);
      const allowed = causes(k, choices((await industryFor(db)) || 'other').barriers);
      const picked = [...new Set(f.getAll('cause').map(String))];
      if (picked.some((x) => !allowed.includes(x))) return 'گزینه‌ها تغییر کرده‌اند. صفحه را تازه کنید.';
      const alert = signal
        ? (await reviewEvidence(db, businessToday())).alerts.find(
            (a) => a.title === signal && a.topic === k && a.example === example,
          )
        : null;
      if (signal && !alert) return 'شواهد تغییر کرده‌اند. دوباره بررسی کنید.';
      const input = new FormData();
      for (const name of ['impact', 'urgency', 'severity', 'تکرار', 'detail'])
        input.set(name, String(f.get(name) ?? ''));
      input.set('topic', k);
      input.set('title', alert?.title || catalog[k].label);
      input.set('stage', 'open');
      input.set('metric', trials[k][1]);
      input.set('outcome', desiredResult(k));
      input.set('confidence', coach ? String(f.get('confidence')||'1') : '1');
      if(coach)for(const key of ['expense','effort','delay'])if(f.get(key))input.set(key,String(f.get(key)));
      input.set('منبع شواهد', alert ? 'داده کیمیا' : coach ? 'مشاهده مربی' : 'تجربه مالک');
      input.set('reason', picked.sort().join('، '));
      if (alert) {
        input.set(
          'outcome',
          (['risk', 'stale'].includes(k) || alert.title.includes('فاصله') ? 'کاهش ' : 'افزایش ') +
            alert.metric,
        );
        input.set('example', alert.example);
        input.set('metric', alert.metric);
      }
      const body = readFinding(input);
      if (alert) {
        body.signal = alert.title;
        body.probe = alert.action;
      }
      const inserted = await db.query(
        `insert into public.business_findings(body,shared)
 select $1::jsonb,true where not exists (
 select from public.business_findings where shared and seller_id=app.current_seller_id() and body->>'stage'<>'closed'
 and body->>'topic'=$2 and (body->>'signal'=$3 or ($3='' and not body ? 'signal' and body->>'reason'=$4 and body->>'detail'=$5)))`,
        [body, k, signal, body.reason, body.detail],
      );
      if (!inserted.rowCount) return 'این مورد در پرونده باز است. همان مسئله را بررسی کنید.';
    });
    if (error) return error;
  } catch {
    return 'ثبت نشد. دسترسی و گزینه‌ها را بررسی کنید.';
  }
  for (const p of ['/', ownerPath, coachPath, '/decisions']) revalidatePath(p);
  redirect(path(store, coach) + (coach ? '&' : '?') + 'saved=1#records');
}

async function vote(store: string, coach: boolean, actor: string, id: string, revision: number, f: FormData) {
  'use server';
  const c = await getSessionClaims(coach ? '/support' : '/growth');
  if (
    !c ||
    c.sub !== actor ||
    c.seller_role !== (coach ? 'support' : 'owner') ||
    (!coach && store !== c.seller_id)
  )
    redirect('/');
  let ok = false;
  try {
    ok = await withTenant(coach ? claimsFor(c, store) : c, async (db) => {
      await lockCase(db);
      const table = coach ? 'finding_checks' : 'finding_votes';
      const r = await db.query(
        `insert into public.${table}(finding_id,revision,snapshot,accepted)
 select id,revision,body,$3 from public.business_findings where seller_id=app.current_seller_id() and id=$1 and revision=$2 and shared`,
        [id, revision, f.get('vote') === 'yes'],
      );
      return r.rowCount === 1;
    });
  } catch {
    ok = false;
  }
  for (const p of ['/', ownerPath, coachPath, '/decisions']) revalidatePath(p);
  redirect(
    path(store, coach) +
      (coach ? '&' : '?') +
      'review=' +
      id +
      '&saved=' +
      (ok ? 'vote' : 'changed') +
      '#records',
  );
}
async function save(
  store: string,
  coach: boolean,
  id: string,
  revision: number,
  author: string,
  mode: 'intro' | 'issue',
  _previous: string,
  f: FormData,
) {
  'use server';
  const c = await getSessionClaims(coach ? '/support' : '/growth');
  if (
    !c ||
    c.sub !== author ||
    c.seller_role !== (coach ? 'support' : 'owner') ||
    (!coach && c.seller_id !== store)
  )
    return 'حساب یا فروشگاه تغییر کرده است. صفحه را تازه کنید.';
  let body;
  try {
    f.set('kind', mode);
    if (!id && mode === 'issue' && !String(f.get('title') ?? '').trim()) {
      const key = String(f.get('topic')) as Key;
      if (Object.hasOwn(catalog, key)) f.set('title', catalog[key].label);
    }
    body = readFinding(f);
  } catch (e) {
    return (e as Error).message;
  }
  try {
    const count = await withTenant(coach ? claimsFor(c, store) : c, async (db) => {
      await lockCase(db);
      const prior = id
        ? (
            await db.query(
              'select body from public.business_findings where seller_id=app.current_seller_id() and id=$1 and revision=$2',
              [id, revision],
            )
          ).rows[0]?.body
        : null;
      if (body.stage === 'doing' && prior?.stage !== 'doing') return 0;
      if (prior?.stage !== 'doing') {
        body.action = prior?.action ?? '';
        body.person = prior?.person ?? '';
        body.actionDay = prior?.actionDay;
      }
      if (!coach) body.confidence = prior?.confidence ?? 1;
      if (prior?.signal)
        Object.assign(body, {
          signal: prior.signal,
          probe: prior.probe,
          title: prior.title,
          topic: prior.topic,
          example: prior.example,
          metric: prior.metric,
          pattern: prior.pattern,
        });
      const values = [body, f.get('shared') === 'on'];
      const result = id
        ? await db.query(
            `update public.business_findings set body=$1,shared=$2,revision=revision+1 where seller_id=app.current_seller_id() and id=$3 and revision=$4 and author=app.current_user_id() and (coalesce(body->>'kind','')='intro')=$5`,
            [...values, id, revision, mode === 'intro'],
          )
        : await db.query('insert into public.business_findings(body,shared) values ($1,$2)', values);
      return result.rowCount;
    });
    if (!count) return 'این نوشته تغییر کرده یا دسترسی ندارید. صفحه را تازه کنید.';
  } catch {
    return 'ثبت نشد. دسترسی ورود اطلاعات و اتصال را بررسی کنید.';
  }
  for (const p of ['/', '/support', '/growth', '/assistant', ownerPath, coachPath]) revalidatePath(p);
  redirect(
    path(store, coach) + (coach ? '&' : '?') + (mode === 'intro' ? 'saved=intro#intro' : 'saved=1#records'),
  );
}

function Summary({ top }: { top: NonNullable<ReturnType<typeof priority>> }) {
  const b = top.first.body;
  return (
    <section className={css.summary}>
      <small>اولویت بررسی</small>
      <strong>{b.title}</strong>
      {b.pattern && (
        <small>
          {Object.entries(b.pattern)
            .map(([k, v]) => k + ' ' + v)
            .join(' · ')}
        </small>
      )}
      <p>
        {b.signal ? 'داده‌های کسب‌وکار' : top.first.origin === 'owner' ? 'دیدگاه مالک' : 'دیدگاه مربی'} ·{' '}
        {impact[b.impact]} {b.due ? ' · مرور ' + faDate(b.due) : ''}
      </p>
      {top.topic !== 'other' && (
        <small>
          {b.topic === 'other' ? 'پیشنهاد از روی متن' : 'موضوع اصلی'} · {topics[top.topic]}
        </small>
      )}
      {top.goal && (
        <p>
          مانده هدف اصلی ·{' '}
          {b.impact !== 'profit' && top.goal.revenueLeft != null && (
            <>درآمد {faToman(top.goal.revenueLeft)} </>
          )}
          {b.impact !== 'revenue' && top.goal.profitLeft != null && <>سود {faToman(top.goal.profitLeft)}</>}
        </p>
      )}
      {top.matched && <p>مالک و مربی هر دو به این موضوع اشاره کرده‌اند. علت را جداگانه بررسی کنید.</p>}
      {top.mismatch && (
        <p>
          نشانه عددی جلسه قبلی مربوط به «{topics[top.signal as keyof typeof topics]}» بود. پیش از تغییر
          برنامه، هر دو موضوع را بسنجید.
        </p>
      )}
      <p>{top.next}</p>
      {b.stage === 'doing' && (
        <small>
          مسئول · {b.person} · معیار · {b.metric}
        </small>
      )}
    </section>
  );
}
export async function Brief({ claims }: { claims: TenantClaims }) {
  if (claims.seller_role !== 'owner') return null;
  const data = await withTenant(claims, (db) => findings(db, businessToday()));
  return (
    <div>
      {data?.top && <Summary top={data.top} />}
      <Link className="btn" href={ownerPath}>
        عارضه‌یابی و بهبود کسب‌وکار
      </Link>
    </div>
  );
}
function RecordView({
  enabled,
  expanded,
  row,
  coach,
  store,
  edit,
  author,
}: {
  enabled: boolean;
  expanded: boolean;
  row: Entry;
  coach: boolean;
  store: string;
  edit: boolean;
  author: string;
}) {
  const b = row.body;
  const reviewed = row.origin === 'support' || row.checked === true;
  const revise = row.confirmed === false || row.checked === false;
  const status = revise
    ? 'نیاز به اصلاح توسط ثبت‌کننده'
    : row.confirmed
      ? 'تأیید نهایی مالک'
      : reviewed
        ? 'منتظر تأیید مالک'
        : 'منتظر بررسی مربی';
  const topic = classify(b);
  const due = b.stage !== 'closed' && b.due && b.due <= businessToday();
  const extra = b.related?.filter((k) => k !== topic && Object.hasOwn(topics, k)) ?? [];
  return (
    <details
      open={expanded}
      id={'issue-' + row.id}
      className={'card card-body ' + css.record}
      data-stage={due ? 'due' : b.stage}
    >
      <summary>
        <span className={css.badges}>
          {b.signal && <b>داده‌های کسب‌وکار</b>}
          {enabled && row.shared && b.stage !== 'closed' && <b>{status}</b>}
          <b>{due ? 'موعد مرور رسیده' : stages[b.stage]}</b>
          {b.stage !== 'closed' && <span>فوریت {levels[b.urgency as keyof typeof levels]}</span>}
          {b.due && <span>{faDate(b.due)}</span>}
        </span>
        <strong>{b.title}</strong>
        {b.pattern && (
          <small>
            {Object.entries(b.pattern)
              .map(([k, v]) => k + ' ' + v)
              .join(' · ')}
          </small>
        )}
        <small>
          {row.origin === 'owner' ? 'مالک' : 'مربی'} · {row.shared ? 'مشترک' : 'خصوصی'} · {topics[topic]} ·{' '}
          {impact[b.impact]}
        </small>
      </summary>
      <small>
        {faDate(row.saved)} · {b.topic !== topic ? 'پیشنهادی · ' : ''}
        {topics[topic]} · شدت {levels[b.severity as keyof typeof levels]} · فوریت{' '}
        {levels[b.urgency as keyof typeof levels]}{' '}
        {coach && <>· اطمینان {levels[b.confidence as keyof typeof levels]}</>}
      </small>
      {b.probe && <p>بررسی شواهد · {b.probe}</p>}
      {row.confirmed && row.shared && b.kind !== 'intro' && b.stage !== 'closed' && (
        <Link className="btn" href={'/decisions?' + new URLSearchParams({ store, issue: row.id })}>
          طراحی راهکار برای همین مسئله
        </Link>
      )}
      {extra.length > 0 && <p>موضوعات مرتبط · {extra.map((k) => topics[k]).join('، ')}</p>}
      {Object.entries(fields).map(([k, label]) => {
        const v = b[k as keyof typeof fields];
        return k !== 'title' && v ? (
          <p key={k}>
            <strong>{label} · </strong>
            {v}
          </p>
        ) : null;
      })}
      {b.actionDay && <p>روز اجرا · {faDate(b.actionDay)}</p>}
      {b.collect && (
        <p>
          <strong>برنامه ثبت داده · </strong>
          {b.collect}
        </p>
      )}
      {b.due && <p>تاریخ مرور · {faDate(b.due)}</p>}
      {enabled &&
        edit &&
        row.shared &&
        b.stage !== 'closed' &&
        !revise &&
        !row.confirmed &&
        (coach ? !reviewed : reviewed) && (
          <form action={vote.bind(null, store, coach, author, row.id, row.revision)}>
            <button className="btn btn-primary" name="vote" value="yes">
              {coach ? 'تأیید و ارسال به مالک' : 'تأیید نهایی عارضه'}
            </button>{' '}
            <button className="btn" name="vote" value="no">
              درخواست اصلاح
            </button>
          </form>
        )}
      {row.mine && edit && (
        <details>
          <summary>ویرایش، تغییر دسترسی یا ثبت نتیجه</summary>
          <p>ذخیره نسخه جدید نیاز به تأیید دوباره دارد و برنامه وابسته از فهرست اجرای امروز خارج می‌شود.</p>
          <Editor
            row={row}
            coach={coach}
            save={save.bind(null, store, coach, row.id, row.revision, author, 'issue')}
          />
        </details>
      )}
    </details>
  );
}
export async function Panel({
  coach,
  store,
  saved,
  review,
}: {
  coach: boolean;
  store?: string;
  saved?: string;
  review?: string;
}) {
  const c = await getSessionClaims(coach ? '/support' : '/growth');
  if (!c || c.seller_role !== (coach ? 'support' : 'owner')) redirect('/');
  const stores = coach ? await withTenant(c, mySupportStores) : [];
  const chosen = stores.find((s) => s.seller_id === store);
  const id = coach ? chosen?.seller_id : c.seller_id;
  const data = id
    ? await withTenant(coach ? claimsFor(c, id) : c, async (db) => {
        if (coach && !(await db.query('select app.shop_guide() ok')).rows[0].ok) return 'denied' as const;
        const edit = !coach || (await db.query('select app.support_may_enter_data() ok')).rows[0].ok;
        const result = await findings(db, businessToday());
        const industry = await industryFor(db);
        return result
          ? {
              ...result,
              edit,
              enabled: await hasVotes(db),
              barriers: choices(industry || 'other').barriers,
              guide: industry ? guideFor(industry) : null,
              check: await reviewEvidence(db, businessToday()),
            }
          : null;
      })
    : null;
  return (
    <main className={'shell ' + css.content}>
      <header className={css.intro}>
        <Link href={coach ? '/support' : '/'}>{coach ? 'میز مربی' : 'امروز'}</Link>
        <h1>{chosen ? 'پروندهٔ ' + chosen.name : 'عارضه‌یابی و بهبود کسب‌وکار'}</h1>
        {id && coach && (
          <Link className="btn" href={'/decisions?store=' + id}>
            پیشنهاد و اقدام
          </Link>
        )}
        <p>
          {coach
            ? 'تحلیل جلسه را مستقیم ثبت کنید. مالک می‌تواند بعداً عارضه را تأیید کند.'
            : 'هر زمان مسئله‌ای دیدید آن را ثبت کنید. معرفی اولیه و داشتن فاکتور الزامی نیست.'}
        </p>
        {coach ? (
          (stores.length > 1 || !chosen) && (
            <form action={coachPath} className={'inline-form ' + css.editor}>
              <label>
                فروشگاه{' '}
                <select name="store" defaultValue={chosen?.seller_id ?? ''} required>
                  <option value="">انتخاب کنید</option>
                  {stores.map((s) => (
                    <option key={s.seller_id} value={s.seller_id}>
                      {s.name}
                    </option>
                  ))}
                </select>
              </label>
              <button className="btn">نمایش پرونده</button>
            </form>
          )
        ) : (
          <Link href="/growth">بازگشت به پرونده رشد</Link>
        )}
      </header>
      {id&&<RealGrowth claims={coach?claimsFor(c,id):c} mode="decision" />}
      {id &&
        (!data ? (
          <p>برای فعال شدن پرونده، پایگاه داده باید به‌روز شود.</p>
        ) : data === 'denied' ? (
          <p>برای این فروشگاه دسترسی مربی به جلسه فعال نیست.</p>
        ) : (
          <>
            {!data.enabled && <p role="alert">برای تأیید عارضه، پایگاه داده را به‌روز کنید.</p>}
            <section className="card card-body">
              <h2>دیدگاه مالک و مربی</h2>
              <p>
                ثبت اولیه مالک اختیاری است. مربی مسئله را ثبت یا بررسی می‌کند. پس از تأیید نهایی مالک، برای هر
                مسئله راهکار جداگانه طراحی کنید.
              </p>
              {data.edit && (
                <Picker coach={coach}
                  key={id}
                  barriers={data.barriers}
                  save={record.bind(null, id, coach, c.sub, '', '')}
                />
              )}
            </section>
            {data.top && <Summary top={data.top} />}
            {data.guide && (
              <details className="card card-body">
                <summary>پرسش و شواهد جلسه برای این صنف</summary>
                <p>{data.guide.probe}</p>
                <p>ثبت روزانه · {data.guide.measure}</p>
                <p>{data.guide.guard}</p>
              </details>
            )}
            <section className="card card-body">
              <h2>تحلیل داده‌های کسب‌وکار</h2>
              <h3>
                {data.check.level === 'unavailable'
                  ? 'بررسی دستی پرونده'
                  : data.check.level === 'empty'
                    ? 'شروع با مشاهده و گفت‌وگو'
                    : data.check.level === 'limited'
                      ? 'داده محدود برای مقایسه فروش'
                      : 'بررسی دو دوره فروش'}
              </h3>
              <p>
                {data.check.level === 'unavailable'
                  ? 'بررسی داده در دسترس نیست. سوابق و دسترسی‌های پرونده تغییر نکرده‌اند.'
                  : data.check.level === 'empty'
                    ? 'بدون فاکتور هم می‌توانید از بخش بالا شروع کنید. با ثبت فروش کافی، هشدارها در همین بخش نمایش داده می‌شوند.'
                    : data.check.level === 'limited'
                      ? 'فعلاً از مشاهدات و نمونه‌های واقعی استفاده کنید. برای مقایسه، در هر دوره ۲۸ روزه دست‌کم ۱۰ فاکتور در ۴ روز متفاوت با مجموع فروش مثبت لازم است.'
                      : 'دو دوره ۲۸ روزه کامل تا پایان دیروز مقایسه شده‌اند. تغییرات فروش می‌تواند از تعطیلی، ثبت ناقص یا فصل خرید باشد.'}
              </p>
              {data.check.level === 'comparable' && (
                <>
                  <h3>هشدارهای کیمیاگر</h3>
                  {!!data.check.missing.length && <p>بررسی نشد · {data.check.missing.join('، ')}</p>}
                  <small>
                    هر بار که پرونده را باز می‌کنید داده‌ها دوباره بررسی می‌شوند. هشدار، علت را اثبات نمی‌کند.
                  </small>
                  {!data.check.alerts.length && <p>در داده‌های قابل بررسی هشداری دیده نشد.</p>}
                  {data.check.alerts.map((a) => {
                    const same = data.rows.filter(
                      (r) => r.shared && r.body.stage !== 'closed' && classify(r.body) === a.topic,
                    );
                    const existing = same.find((r) => r.body.signal === a.title);
                    return (
                      <details key={a.title}>
                        <summary>{a.title}</summary>
                        <p>{a.example}</p>
                        {a.level&&<p>{confidenceLabels[a.level]} · {confidenceAdvice[a.level]}</p>}
                        <p>{a.action}</p>
                        {same.map((r) => (
                          <p key={r.id}>
                            <FilterLink
                              href={
                                path(id, coach) + (coach ? '&' : '?') + 'review=' + r.id + '#issue-' + r.id
                              }
                            >
                              {r.body.signal ? 'پرونده داده‌ای' : 'دیدگاه مرتبط'} · {r.body.title}
                            </FilterLink>
                          </p>
                        ))}
                        {!existing && data.edit && (
                          <Picker coach={coach}
                            signal={a.topic}
                            barriers={data.barriers}
                            save={record.bind(null, id, coach, c.sub, a.title, a.example)}
                          />
                        )}
                      </details>
                    );
                  })}
                  <details>
                    <summary>معیار هشدارها</summary>افت حداقل ۲۰٪ فروش یا میانگین فاکتور، افت حاشیه سود
                    به‌اندازه ۵ واحد درصد با هزینه‌های ثبت‌شده، افت سهم خریداران چندباره به‌اندازه ۱۰ واحد
                    درصد یا سهم حداقل ۵۰٪ سه مشتری اول. برای دو مورد آخر در هر دوره حداقل ۱۰ خریدار و شناسایی
                    مشتری در ۸۰٪ فاکتورها لازم است.
                  </details>
                </>
              )}
            </section>
            <details id="intro" className="card card-body" open={saved === 'intro'}>
              <summary>یادداشت تکمیلی معرفی (اختیاری)</summary>
              {saved === 'intro' && <p role="status">معرفی ذخیره شد.</p>}
              {data.introductions.map((r) => (
                <div key={r.id}>
                  <b>
                    {r.origin === 'owner' ? 'مالک' : 'مربی'} · {r.shared ? 'مشترک' : 'خصوصی'}
                  </b>
                  <p>{r.body.detail}</p>
                  {data.edit && r.mine && (
                    <details>
                      <summary>ویرایش معرفی</summary>
                      <Editor
                        coach={coach}
                        intro
                        row={r}
                        save={save.bind(null, id, coach, r.id, r.revision, c.sub, 'intro')}
                      />
                    </details>
                  )}
                </div>
              ))}
              <Link className="btn" href={'/decisions?store=' + id + '#profile'}>
                شناسنامه مشترک کسب‌وکار
              </Link>
              {data.edit && !data.introductions.some((r) => r.mine) && (
                <Editor coach={coach} intro save={save.bind(null, id, coach, '', 0, c.sub, 'intro')} />
              )}
              {!data.edit && !data.introductions.length && <p>هنوز معرفی مشترکی ثبت نشده است.</p>}
            </details>
            {data.edit ? (
              <details key={id + ':' + data.rows.length} className={'card card-body ' + css.add}>
                <summary>
                  {coach ? 'سایر موارد، یادداشت خصوصی یا ورود گزارش' : 'سایر موارد یا یادداشت خصوصی'}
                </summary>
                <p>
                  برای هر موضوع یک نوشته ثبت کنید. ثبت مسئله، هدف مالی را تغییر نمی‌دهد و به معنی تأیید مالک
                  نیست.
                </p>
                <Editor
                  barriers={data.barriers}
                  key={id}
                  coach={coach}
                  save={save.bind(null, id, coach, '', 0, c.sub, 'issue')}
                />
              </details>
            ) : (
              <p>دسترسی شما فقط برای مشاهده است. مالک می‌تواند مجوز ورود داده را فعال کند.</p>
            )}
            <section id="records">
              {saved === 'changed' && <p role="alert">تصمیم ثبت نشد. نسخه یا دسترسی را دوباره بررسی کنید.</p>}
              {saved === 'vote' && <p role="status">نظر شما ثبت شد.</p>}
              {saved === '1' && (
                <p className="notice" role="status">
                  نوشته ذخیره شد.
                </p>
              )}
              <h2>مسائل و برنامه‌های بهبود</h2>
              {!!data.rows.length && (
                <div className={css.counts}>
                  {(['open', 'doing', 'closed'] as const).map((stage) => (
                    <div key={stage}>
                      <strong>
                        {data.rows.filter((r) => r.body.stage === stage).length.toLocaleString('fa-IR')}
                      </strong>{' '}
                      {stages[stage]}
                    </div>
                  ))}
                </div>
              )}
              <details className={css.help}>
                <summary>ترتیب اولویت‌ها چگونه تعیین می‌شود؟</summary>
                <small>
                  موعدهای رسیده در اولویت‌اند. سپس مجموع شدت و فوریت ملاک است. در امتیاز برابر، مسئله مرتبط با
                  هدف مالی محقق‌نشده مقدم است. موارد مرورشده در سوابق می‌مانند.
                </small>
              </details>
              {!data.rows.length && <p>هنوز نوشته‌ای برای نمایش وجود ندارد.</p>}
              {(['open', 'doing', 'closed'] as const).map((stage) => {
                const entries = data.rows.filter((r) => r.body.stage === stage);
                if (!entries.length) return null;
                return (
                  <section key={stage}>
                    <h3>
                      {
                        {
                          open: 'مسائل شناسایی‌شده',
                          doing: 'اقدامات در حال اجرا',
                          closed: 'نتایج و سوابق بهبود',
                        }[stage]
                      }
                    </h3>
                    {entries.map((row) => (
                      <RecordView
                        key={row.id + row.revision}
                        enabled={data.enabled}
                        expanded={review === row.id}
                        row={row}
                        coach={coach}
                        store={id}
                        edit={data.edit}
                        author={c.sub}
                      />
                    ))}
                  </section>
                );
              })}
            </section>
            {coach && (
              <Link href={'/support?route=' + id + '#work-' + id}>
                بازگشت به جلسه هدایت‌شده و برنامه فروشگاه
              </Link>
            )}
          </>
        ))}
    </main>
  );
}
