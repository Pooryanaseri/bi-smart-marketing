import {RealGrowth} from '../real-growth';
import { marketEvidence, responseFor } from '@/modules/competitors/response';
import {connected} from '@/modules/support/economic';
import Evidence from './evidence';
import { FilterLink } from '../filter-link';
import { approvedIssues } from '@/modules/support/confirmation';
import { trials, evidenceTrials } from '@/modules/support/causes';
import { catalog, type Key } from '@/modules/support/topics';
import ProfileInputs from './profile';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faInt } from '@/lib/format';
import { INDUSTRIES, CYCLES, CHANNELS } from '@/lib/business-profile.mjs';
import { claimsFor } from '@/modules/support';
import { context, native, people, plans, targets, usable, installed } from '@/modules/support/reviews';
import {
  groups,
  goals,
  risks,
  modes,
  sales,
  recommend,
  eligible,
  routeIssue,
  suggestions,
  type Plan,
} from '@/modules/support/audience';
import { change } from './actions';
import Form from './audience-form';
import s from './board.module.css';
export const dynamic = 'force-dynamic';
const names: Record<string, string> = {
  pending: 'منتظر بررسی',
  info: 'نیاز به اطلاعات',
  rejected: 'رد شده',
  consent: 'منتظر مجوز مالک',
  ready: 'تأیید شده',
  done: 'نتیجه ثبت شد',
  cancelled: 'لغو شده',
};
const messages: Record<string, string> = {
  saved: 'تغییر ثبت شد.',
  duplicate:
    'همین اقدام برای این گروه و زمان در برنامه‌ها وجود دارد. برنامه قبلی را بررسی کنید یا اقدام دیگری انتخاب کنید.',
  invalid: 'تاریخ، هزینه، نوع اقدام و محدودیت‌ها را بررسی کنید. وصول فقط برای چک معوق است.',
  members: 'تعداد و کد مشتریان واجد شرایط را کنترل کنید.',
  changed: 'شرایط تغییر کرده است. آخرین نسخه را دوباره بررسی کنید.',
  note: 'دلیل یا نتیجه را بنویسید.',
  failed: 'ذخیره نشد. دسترسی، وضعیت و نسخه پیشنهاد را بررسی کنید.',
};
export default async function Page({ searchParams }: { searchParams: Promise<Record<string, string>> }) {
  const c = await getSessionClaims('/decisions');
  if (!c || !['owner', 'support'].includes(c.seller_role ?? '')) redirect('/');
  const q = await searchParams,
    store = c.seller_role === 'owner' ? c.seller_id : q.store || c.seller_id;
  if (!/^[a-f0-9-]{36}$/i.test(store)) redirect('/support');
  const day = businessToday();
  const data = await withTenant(c.seller_role === 'owner' ? c : claimsFor(c, store), async (db) => {
    if (!(await installed(db))) return 'upgrade';
    const ctx = await context(db);
    if (!ctx) return null;
    const shop = (await db.query('select name from public.sellers where id=app.current_seller_id()')).rows[0]
      .name;
    const issues = await approvedIssues(db);
    return {
      ...ctx,
      market:q.market ? await marketEvidence(db,q.market,day) : null,
      shop,
      issues,
      list: await plans(db,issues),
      matches: Object.fromEntries(
        (
          await db.query(`
        WITH matched AS (
        SELECT p.id,v.id AS invoice,v.subtotal-v.discount_amount AS revenue,
          p.body->'market'->>'product' AS product,
          count(v.id) OVER(PARTITION BY v.id) AS memberships
        FROM public.coach_reviews p JOIN public.v_valid_invoices v
          ON v.seller_id=p.seller_id AND v.status='completed' AND v.customer_id IS NOT NULL
          AND p.body->'ids' ? v.customer_id::text AND v.purchased_at>=p.decided AND v.purchased_at<=p.modified
          AND ((v.purchased_at AT TIME ZONE app.business_tz())::date)::text BETWEEN p.body->>'start' AND p.body->>'end'
        WHERE p.seller_id=app.current_seller_id() AND p.kind='plan' AND p.state='done' AND p.decided IS NOT NULL
          AND jsonb_typeof(p.body->'ids')='array' AND p.body->'ids'<>'[]'::jsonb
         )
        SELECT m.id,count(*)::int AS orders,
          count(*) FILTER(WHERE memberships>1)::int AS shared,
          coalesce(sum(m.revenue) FILTER(WHERE memberships=1),0) AS revenue,
          sum(item.sales) FILTER(WHERE memberships=1) AS target_sales
        FROM matched m LEFT JOIN LATERAL (
          SELECT sum(it.quantity*it.unit_price-coalesce(it.discount_amount,0)) AS sales
            FROM public.invoice_items it WHERE m.product IS NOT NULL AND it.invoice_id=m.invoice
              AND it.seller_id=app.current_seller_id() AND it.product_id::text=m.product
        ) item ON true GROUP BY m.id`)
        ).rows.map((x) => [x.id, x]),
      ),
      pool: await people(db, day),
      queue: ctx.authority === 'support' ? await native(db) : [],
    };
  });
  if (!data || data === 'upgrade')
    return (
      <main className="shell">
        <p>
          {data === 'upgrade'
            ? 'برای فعال شدن بخش پیشنهادها پایگاه داده را به‌روز کنید.'
            : 'مجوز بررسی پیشنهادهای این فروشگاه فعال نیست. دسترسی به اطلاعات مشتریان، فروش، اطلاعات مالی، هدف، گزارش‌ها، کالا، بازاریابی و تنظیمات را بررسی کنید.'}
        </p>
      </main>
    );
  const { profile: p, owner, decide, authority, list, pool, queue } = data;
  const bind = { actor: c.sub, store, stamp: data.stamp };
  if (q.market && !data.market) return <main className="shell"><p role="alert">
    نشانه معتبر و تازه برای این رقیب در دسترس نیست. لینک و آخرین مشاهده را در دیده‌بان بررسی کنید.
  </p><Link href="/competitors">بازگشت به دیده‌بان رقبا</Link></main>;
  const proposal = data.market ? responseFor(data.market,p,pool,q.group) : null;
  const issue = proposal ? undefined : q.issue === undefined ? data.issues[0] : data.issues.find((i) => i.id === q.issue);
  const contextTitle = [issue?.title, issue?.reason].filter(Boolean).join(' · ');
  const route = routeIssue(issue?.topic ?? '', contextTitle, pool, p);
  const group = proposal?.group ?? (Object.hasOwn(groups, q.group) ? (q.group as Plan['group']) : route.group);
  const goal = proposal ? proposal.goal :
    group === 'late'
      ? 'collect'
      : Object.hasOwn(goals, q.goal) && q.goal !== 'collect'
        ? (q.goal as Plan['goal'])
        : route.goal === 'collect'
          ? 'convert'
          : route.goal;
  const options = proposal ? [] : suggestions(p, group, goal, issue?.topic ?? '', contextTitle);
  const trial =
    issue && Object.hasOwn(catalog, issue.topic) && group !== 'late' ? trials[issue.topic as Key] : null;
  if (issue && trial) {
    const probe = issue.probe || catalog[issue.topic as Key].probe;
    if (group === 'custom' && !['sales', 'basket', 'return', 'service'].includes(issue.topic)) {
      options.splice(0, options.length, trial[0], probe);
    } else {
      options.push(trial[0], probe);
    }
  }
  const related =
    issue && issue.topic !== 'other'
      ? data.issues.filter((i) => connected(issue,i))
      : [];
  if (issue?.evidence && group !== 'late') {
    const alternative = evidenceTrials[issue.topic as Key];
    if (alternative) options.unshift(alternative);
  }
  const members = eligible(pool, group, 'observe', ['mixed', 'credit'].includes(p.model)).slice(0, 10);
  const choice = Number(q.choice) || 0;
  const prev = list.filter(
    (r) => r.body.market?.id === proposal?.market.id && r.body.finding?.id === issue?.id && r.body.group === group && r.body.goal === goal,
  );
  const learned = prev.find((r) => r.state === 'done' && r.body.result?.outcome === 'positive');
  const last = prev.find((r) => r.state === 'rejected' || r.state === 'done');

  const draft: Plan = {
    group,
    goal,
    ...recommend(p, group, goal),
    ...(issue ? { finding: { id: issue.id, revision: issue.revision, source: issue.source } } : {}),
    issue: issue?.title || goals[goal],
    mode: 'batch',
    person: 'مالک',
    start: day,
    end: day,
    cap: members.length || 10,
    cost: '0',
    label:
      group === 'custom' || group === 'prospect' ? groups[group] + ' · ' + (issue?.title || goals[goal]) : '',
    risk: 'observe',
    ids: members.map((x) => x.id),
    note: '',
    message: '',
    profile: data.stamp,
  };
  if (proposal) {
    draft.market=proposal.market;
    draft.issue=proposal.issue;
    draft.action=proposal.action;
    draft.metric=proposal.metric;
    draft.reason=proposal.reason;
    if (proposal.market.reviewOnly) { draft.cap=1; draft.label='بررسی داخلی یک منبع'; }
  }
  if (options[choice]) draft.action = options[choice];
  if (
    (last?.state === 'rejected' && last.body.action === draft.action) ||
    (last?.body.result?.outcome === 'negative' && last.body.action === draft.action)
  ) {
    draft.action =
      'پیش از تکرار روش قبلی، مانع اجرا و دلیل نتیجه قبلی را در جلسه بررسی و روش جایگزین را ثبت کنید.';
  }
  if (issue) {
    draft.reason += ' · ' + issue.source + ' · ' + contextTitle;
    if (trial && draft.action === trial[0]) draft.metric = trial[1];
    else if (issue.metric) draft.metric = issue.metric;
  }
  return (
    <main className={'shell ' + s.board}>
      <header className={s.hero}>
        <Link href={owner ? '/growth' : '/support'}>{owner ? 'پرونده رشد' : 'میز مربی'}</Link> · {data.shop}
        <h1>پیشنهاد و اقدام</h1>
        <p>
          تصمیم‌گیر · {authority === 'owner' ? 'مالک فروشگاه' : 'مربی مجاز فروشگاه'} ·{' '}
          {faInt(list.filter((r) => r.state === 'pending').length)} برنامه منتظر بررسی
        </p>
        <small>
          فقط برنامه تأییدشده برای اجرا روی «امروز» می‌آید. تماس، تغییر قیمت و هزینه به اجازه مالک هم نیاز
          دارند. ثبت برنامه به‌تنهایی پیامی نمی‌فرستد و قیمت را تغییر نمی‌دهد.
        </small>
      </header>
      <RealGrowth claims={c.seller_role==='owner'?c:claimsFor(c,store)} mode="decision" />
      {owner && authority === 'support' && !data.hasCoach && (
        <div className={s.hint} role="status">
          <strong>منتظر تعیین مربی مجاز</strong>
          <p>
            ثبت پیشنهاد باز است. تا زمانی که مربی فعال و مجاز نباشد، پیشنهاد به اجرا نمی‌رسد. تخصیص مربی و
            مجوزهای او را بررسی کنید.
          </p>
          <Link href="/team">بررسی دسترسی تیم</Link>
        </div>
      )}
      {Object.hasOwn(messages, q.msg) && (
        <p className={s.hint} role="status">
          {messages[q.msg]}
        </p>
      )}
      {owner&&<details className={s.box} id="evidence-panel"><summary>یافته‌های خودکار و نتایج</summary><Evidence/></details>}
      <details className={s.box} id="profile">
        <summary>
          شناسنامه مشترک · {INDUSTRIES[p.industry] || p.industry} · {sales[p.model]}
        </summary>
        <p>
          {CYCLES[p.cycle] || 'چرخه نامشخص'} ·{' '}
          {p.channels
            .split(',')
            .map((k) => CHANNELS[k])
            .join('، ')}
        </p>
        {owner && <Link href="/settings#profile-h">ویرایش صنف و کانال‌های فروش</Link>}
        <form action={change.bind(null, { ...bind, kind: 'profile', id: store, version: data.version })}>
          <div className={s.grid}>
            <ProfileInputs p={p} />
            <label>
              سقف هزینه هر اقدام (تومان)
              <input
                name="budget"
                inputMode="numeric"
                defaultValue={p.budget}
                placeholder="خالی یعنی تعیین نشده"
              />
            </label>
          </div>
          <label>
            <input type="checkbox" name="noDiscount" defaultChecked={p.noDiscount} /> تغییر قیمت یا تخفیف
            ممنوع
          </label>
          <label>
            <input type="checkbox" name="noContact" defaultChecked={p.noContact} /> ارتباط تبلیغاتی مستقیم
            ممنوع
          </label>
          <p>
            ذخیره شناسنامه برنامه‌های قبلی را تا بازبینی دوباره متوقف می‌کند. یادداشت‌های آزاد را مربی بررسی
            می‌کند.
          </p>
          <button className="btn btn-primary">ذخیره شناسنامه</button>
        </form>
      </details>
      <details id="market-plan" className={s.box} open={!!proposal||!owner||!list.length||q.issue!==undefined||!!q.group}>
        <summary>از مسئله تا اقدام · طراحی پیشنهاد</summary>
        {q.issue && !issue && (
          <p role="alert">این نسخه در فهرست تأییدشده نیست. پیشنهاد زیر برای هدف مستقل است.</p>
        )}
        {issue && (
          <p>
            {issue.source} · {issue.title}
            {issue.reason ? ' · علت احتمالی ' + issue.reason : ''}
          </p>
        )}
        {issue?.evidence && <p>شاهد ثبت‌شده · {issue.evidence}</p>}
        {related.length>0&&<p>این مسائل ممکن است مرتبط باشند. پیش از ساخت برنامه تازه، اقدام‌های مشترک را بررسی کنید.</p>}
        {list.filter(r=>!['cancelled','done','rejected'].includes(r.state)&&[issue,...related].some(i=>i&&i.id===r.body.finding?.id)).map(r=><p key={r.id}><a href={'#r-'+r.id}>برنامه موجود · {r.body.action} · {names[r.state]}</a></p>)}
        {related.map((i) => (
          <p key={i.id}>
            <FilterLink href={'/decisions?' + new URLSearchParams({ store, issue: i.id })}>
              موضوع مرتبط · {i.source} · {i.title}
            </FilterLink>
            {i.evidence && <small> · {i.evidence}</small>}
            {i.reason && <small> · علت احتمالی {i.reason}</small>}
          </p>
        ))}
        {proposal ? <>
          <p><bdi>{data.market?.label}</bdi></p>
          <Link href={'/competitors?focus='+proposal.market.id+'#sources'}>مشاهده منبع</Link>
          {proposal.available.length>1 && <form className={s.row}>
            <input type="hidden" name="market" value={proposal.market.id}/>
            <input type="hidden" name="store" value={store}/>
            <select name="group" aria-label="گروه هدف فروشگاه" defaultValue={group}>
              {proposal.available.map(g=><option key={g} value={g}>{groups[g]}</option>)}
            </select>
            <button className="btn">تغییر گروه هدف</button>
          </form>}
        </> : <>
        <p>مسئله را انتخاب کنید تا گروه، معیار و اقدام پیشنهاد شود.</p>
        <form>
          <input type="hidden" name="store" value={store} />
          <div className={s.grid}>
            {!!data.issues.length && (
              <label>
                عارضه تأییدشده
                <select name="issue" defaultValue={issue?.id || ''}>
                  <option value="">هدف مستقل</option>
                  {data.issues.map((i) => (
                    <option key={i.id} value={i.id}>
                      {i.source} · {i.title}
                    </option>
                  ))}
                </select>
              </label>
            )}
            <details>
              <summary>تنظیم پیشرفته گروه و هدف</summary>
              <label>
                گروه مشتری
                <select name="group" defaultValue={q.group || ''}>
                  <option value="">انتخاب خودکار</option>
                  {Object.entries(groups).map(([v, t]) => (
                    <option key={v} value={v}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                هدف
                <select name="goal" defaultValue={q.goal || ''}>
                  <option value="">انتخاب خودکار</option>
                  {Object.entries(goals).map(([v, t]) => (
                    <option key={v} value={v}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
            </details>
          </div>
          <button className="btn">نمایش پیشنهاد کیمیاگر</button>
        </form></>}
        <div className={s.hint} key={draft.reason}>
          <b>
            {proposal?.market.reviewOnly ? 'بررسی داخلی منبع رقیب' : groups[group]+' · '+goals[goal]}
          </b>
          {proposal && <small>{proposal.reason}</small>}
          <small>پیشنهاد برای امروز · {faInt(draft.cap)} مورد · مسئول پیشنهادی مالک</small>
          <strong>{draft.action}</strong>
          <details>
            <summary>چرا این پیشنهاد؟</summary>
            {!proposal && <p>{draft.reason}</p>}
            <p>
              گروه بر اساس نوع مسئله و دسترسی به سوابق پیشنهاد شده است. پیش از اجرا، تناسب و فهرست مخاطبان را
              کنترل کنید.
            </p>
          </details>
          {options.length > 1 && (
            <div className={s.row}>
              {options.map((v, i) => (
                <FilterLink
                  key={v}
                  className="btn"
                  aria-current={choice === i ? 'page' : undefined}
                  href={
                    '/decisions?' +
                    new URLSearchParams({ store, issue: issue?.id || '', group, goal, choice: String(i) })
                  }
                >
                  {choice === i ? '✓ ' : ''}
                  {v}
                </FilterLink>
              ))}
            </div>
          )}
          <p>معیار · {draft.metric}</p>
          {draft.guidance ? (
            <details>
              <summary>راهنمای مربی برای این صنف</summary>
              <p>پرسش جلسه · {draft.guidance.probe}</p>
              <p>از روز اول ثبت کنید · {draft.guidance.measure}</p>
              <p>هنگام ارزیابی · {draft.guidance.guard}</p>
            </details>
          ) : (
            group !== 'late' && (
              <small>پیشنهاد عمومی است. مربی باید جزئیات این صنف را در برنامه وارد کند.</small>
            )
          )}
        </div>
        {last && <p>آخرین تجربه این گروه و هدف · {last.body.result?.note || last.body.note}</p>}
        {learned && (
          <p>اقدام با نتیجه مثبت گزارش‌شده · {learned.body.action} · پیش از تکرار، شرایط فعلی را بسنجید.</p>
        )}
        <details key={choice + group + goal + data.stamp + (issue?.id || '')}>
          <summary>تدوین برنامه برای {groups[group]}</summary>
          {!proposal && data.issues.length > 0 && <p>مسائل مشترک پرونده · {data.issues.map((r) => r.title).join('، ')}</p>}
          <form action={change.bind(null, { ...bind, kind: 'plan', id: '', version: 0, draft })}>
            <Form store={store} b={draft} day={day} p={p} pool={pool} edit={false} review={false} />
          </form>
        </details>
      </details>
      {queue.length > 0 && (
        <details className={s.box}>
          <summary>کمپین‌ها و پیشنهادهای هوشمند · {faInt(queue.length)}</summary>
          <p>
            پس از تأیید مربی، مالک در گزارش همین نسخه را تأیید یا رد می‌کند. تغییر متن، مبلغ یا مخاطب نیازمند
            بررسی دوباره است.
          </p>
          {queue.map((n) => (
            <details key={n.id} id={'r-' + n.id}>
              <summary>
                {n.title} ·{' '}
                {n.state === 'ready' && !n.live
                  ? 'بررسی دوباره'
                  : n.state === 'ready'
                    ? 'تأیید مربی ثبت شد'
                    : names[n.state]}
              </summary>
              <p>{n.description}</p>
              {n.terms.customer_id != null && (
                <p>کد مشتری · {pool.find((m) => m.id === n.terms.customer_id)?.code ?? 'ناموجود'}</p>
              )}
              <small>
                {[
                  'message_b',
                  'budget',
                  'incentive_type',
                  'incentive_discount_pct',
                  'audience',
                  'expected_cost',
                  'recommended_incentive',
                  'recommended_channel',
                  'risk_level',
                ].map((k, i) =>
                  n.terms[k] != null ? (
                    <span key={k}>
                      {['متن دوم', 'بودجه', 'مشوق', 'درصد', 'گروه', 'هزینه', 'مشوق', 'کانال', 'ریسک'][i]} ·{' '}
                      {formatTerm(n.terms[k])}{' '}
                    </span>
                  ) : null,
                )}
              </small>
              {n.note && <p>{n.note}</p>}
              {decide && !owner && (
                <form
                  action={change.bind(null, {
                    ...bind,
                    kind: n.kind,
                    id: n.id,
                    version: n.version,
                    terms: n.raw,
                  })}
                >
                  <label>
                    دلیل یا توضیح
                    <input name="note" maxLength={500} />
                  </label>
                  <div className={s.row}>
                    <button className="btn btn-primary" name="op" value="ready">
                      تأیید برای مالک
                    </button>
                    <button className="btn" name="op" value="info">
                      اطلاعات بیشتر
                    </button>
                    <button className="btn" name="op" value="rejected">
                      رد با دلیل
                    </button>
                  </div>
                </form>
              )}
            </details>
          ))}
          {owner && <Link href="/report">تصمیم نهایی و اجرا در گزارش فروشگاه</Link>}
        </details>
      )}
      <h2>برنامه‌ها و سوابق تصمیم</h2>
      {!list.length && <p>هنوز برنامه‌ای ثبت نشده است.</p>}
      {[...list].sort((a,b)=>Number(['done','cancelled','rejected'].includes(a.state))-Number(['done','cancelled','rejected'].includes(b.state))).map((r) => {
        const b = r.body,
          ok = usable(r, data, day, pool),
          closed = ['done', 'cancelled'].includes(r.state);
        const save = change.bind(null, { ...bind, kind: 'plan' as const, id: r.id, version: r.version });
        return (
          <details open={!closed&&r.state!=='rejected'} className={s.box} id={'r-' + r.id} key={r.id + r.version}><summary>{names[r.state]} · {b.action}</summary>
            <div className={s.row}>
              <span>{names[r.state]}</span>
              <span>
                {groups[b.group]} {b.label}
              </span>
              <span>{modes[b.mode]}</span>
            </div>
            <h3>
              {b.finding && b.finding.source + ' · '}
              {b.issue} · {goals[b.goal]}
            </h3>
            {b.market && <Link prefetch={false} href={'/competitors?focus='+b.market.id+'#sources'}>مشاهده منبع رقیب</Link>}
          <details><summary>چرا این اقدام؟</summary><p>{b.reason}</p></details>
            <p>
              {b.person} · {faDate(b.start)} {b.end !== b.start && ' تا ' + faDate(b.end)} · {risks[b.risk]} ·{' '}
              {b.costKind && b.costKind + ' · '}
              {b.costUnknown ? 'هزینه نامشخص' : faInt(Number(b.cost)) + ' تومان'}
            </p>
            <p>معیار · {b.metric}</p>
            {b.guidance && (
              <details>
                <summary>شواهد لازم برای ارزیابی</summary>
                <p>{b.guidance.measure}</p>
                <p>{b.guidance.guard}</p>
              </details>
            )}
            {b.message && <p>متن · {b.message}</p>}
            {b.note && <p>توضیح · {b.note}</p>}
            {!closed && ['ready', 'consent'].includes(r.state) && !ok && (
              <p role="status">
                اجرا متوقف است. تأیید نسخه عارضه، تاریخ، مجوز مربی، اعتبار منبع رقیب، شرایط گروه یا شناسنامه را بازبینی کنید.
              </p>
            )}
            {!closed && (
              <details>
                <summary>مخاطبان فعلی و شرایط</summary>
                <p>سقف روزانه · {faInt(b.cap)}</p>
                {targets(b, p, pool)
                  .map((m) => m.code)
                  .join('، ') || 'بدون فهرست اسامی'}
              </details>
            )}
            {owner&&!closed&&<Link href="/growth#human">درخواست بازبینی از مربی</Link>}
            {owner && ok && r.state === 'consent' && (
              <form action={save}>
                <button className="btn btn-primary" name="op" value="consent">
                  مجوز مالک برای همین برنامه
                </button>
              </form>
            )}
            {!closed && (
              <details>
                <summary>
                  {decide && ['pending', 'info'].includes(r.state)
                    ? 'بررسی، اصلاح و تصمیم'
                    : 'اصلاح و ارسال برای بررسی مجدد'}
                </summary>
                <form action={save}>
                  <Form store={store}
                    b={b}
                    day={day}
                    p={p}
                    pool={pool}
                    review={decide && ['pending', 'info'].includes(r.state) && b.profile === data.stamp}
                    edit
                  />
                </form>
              </details>
            )}
            {owner && r.state === 'ready' && b.start <= day && (!b.market || r.live) && (
              <details>
                <summary>ثبت اجرای واقعی و نتیجه</summary>
                <form action={save}>
                  <div className={s.grid}>
                    <label>
                      نتیجه مشاهده‌شده
                      <select name="outcome">
                        <option value="unknown">نامشخص</option>
                        <option value="positive">مثبت</option>
                        <option value="negative">منفی</option>
                      </select>
                    </label>
                    <label>
                      هزینه واقعی (تومان)
                      <input name="actual" required inputMode="numeric" />
                    </label>
                    <label>
                      درآمد (تومان)
                      <input name="revenue" inputMode="numeric" />
                    </label>
                    <label>
                      سود (تومان)
                      <input type="number" name="profit" />
                    </label>
                    <label>
                      مقدار معیار موفقیت
                      <input name="success" />
                    </label>
                  </div>
                  <label>
                    شرح اجرا و شواهد
                    <textarea name="note" required />
                  </label>
                  <button className="btn btn-primary" name="op" value="done">
                    ثبت نتیجه و پایان
                  </button>
                </form>
              </details>
            )}
            {b.result && (
              <p className={s.hint}>
                گزارش مسئول اقدام · {b.result.note} · {b.result.success} · گزارش مجری · هزینه {amountLabel(b.result.cost)}{' '}
                · درآمد {amountLabel(b.result.revenue)} · سود {amountLabel(b.result.profit)} تومان · <br />
                {data.matches[r.id] ? (
                  <>
                    خرید مخاطبان در بازه برنامه و پس از تأیید ·{' '}
                    {faInt(data.matches[r.id].orders)} فاکتور · {faInt(data.matches[r.id].shared)} مشترک با برنامه‌های دیگر ·
                    فروش پس از کنار گذاشتن فاکتورهای مشترک {amountLabel(data.matches[r.id].revenue)} تومان
                    {b.market?.product && <> · از کالای هدف پیش از تخفیف کلی فاکتور {amountLabel(data.matches[r.id].target_sales??'0')} تومان</>}
                  </>
                ) : (
                  'فاکتور منطبق پیدا نشد یا فهرست مخاطبان یا زمان تأیید موجود نیست.'
                )}{' '}
                این فروش میزان اثر اقدام را مشخص نمی‌کند. <Link href="/uplift">سنجش اثر کمپین‌های دارای گروه مقایسه</Link>
              </p>
            )}
            <details>
              <summary>سابقه تصمیم‌ها</summary>
              {r.history.map((h, i) => (
                <p key={i}>
                  {faDate(h.at)} · {h.role === 'support' ? 'مربی' : 'مالک'} · {names[h.state]} · {h.action}{' '}
                  {h.note}
                </p>
              ))}
            </details>
            {!closed && (
              <form action={save}>
                <button name="op" className="btn" value="cancelled">
                  توقف و لغو برنامه
                </button>
              </form>
            )}
          </details>
        );
      })}
    </main>
  );
}

function formatTerm(value: unknown): string {
  const words: Record<string, string> = {
    none: 'بدون مشوق',
    discount: 'تخفیف',
    wallet_credit: 'اعتبار کیف پول',
    gift: 'هدیه',
    free_shipping: 'ارسال رایگان',
    sms: 'پیامک',
    email: 'ایمیل',
    low: 'کم',
    medium: 'متوسط',
    high: 'زیاد',
    dashboard: 'داخل برنامه',
    ...groups,
  };
  if (Array.isArray(value)) return value.map(formatTerm).join('، ');
  if (value && typeof value === 'object') return Object.values(value).map(formatTerm).join('، ');
  return Object.hasOwn(words, String(value)) ? words[String(value)] : String(value);
}

function amountLabel(v: unknown) {
  return v == null || v === '' ? '—' : Number(v).toLocaleString('fa-IR');
}
