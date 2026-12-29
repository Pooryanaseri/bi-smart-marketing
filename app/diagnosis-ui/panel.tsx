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
async function save(
  store: string,
  coach: boolean,
  id: string,
  revision: number,
  author: string,
  mode: 'intro' | 'alert' | 'issue',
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
    if (mode === 'alert' && (!coach || f.get('checked') !== 'on')) return 'ابتدا شواهد را بررسی کنید.';
    f.set('kind', mode);
    body = readFinding(f);
  } catch (e) {
    return (e as Error).message;
  }
  try {
    const count = await withTenant(coach ? claimsFor(c, store) : c, async (db) => {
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
        {top.first.origin === 'owner' ? 'دیدگاه مالک' : 'دیدگاه مربی'} · {impact[b.impact]}{' '}
        {b.due ? ' · مرور ' + faDate(b.due) : ''}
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
  expanded,
  row,
  coach,
  store,
  edit,
  author,
}: {
  expanded: boolean;
  row: Entry;
  coach: boolean;
  store: string;
  edit: boolean;
  author: string;
}) {
  const b = row.body;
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
        {levels[b.urgency as keyof typeof levels]} · اطمینان {levels[b.confidence as keyof typeof levels]}
      </small>
      {row.shared && b.kind !== 'intro' && b.stage !== 'closed' && (
        <Link className="btn" href={'/decisions?' + new URLSearchParams({ store, issue: row.id })}>
          دیدن پیشنهاد برای همین مسئله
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
      {row.mine && edit && (
        <details>
          <summary>ویرایش، تغییر دسترسی یا ثبت نتیجه</summary>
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
        const industry = (
          await db.query(
            "select coalesce(b.industry_key,s.industry,'other') k from public.sellers s left join public.business_profiles b on b.seller_id=s.id where s.id=app.current_seller_id()",
          )
        ).rows[0]?.k;
        return result
          ? {
              ...result,
              edit,
              barriers: choices(industry || 'other').barriers,
              guide: industry ? guideFor(industry) : null,
              check: await reviewEvidence(db, businessToday(), coach),
            }
          : null;
      })
    : null;
  return (
    <main className={'shell ' + css.content}>
      <header className={css.intro}>
        <Link href={coach ? '/support' : '/'}>{coach ? 'میز مربی' : 'امروز'}</Link>
        <h1>{chosen ? 'پروندهٔ ' + chosen.name : 'عارضه‌یابی و بهبود کسب‌وکار'}</h1>
        {id && (
          <Link className="btn" href={'/decisions?store=' + id}>
            پیشنهاد برای گروه مشتری و تأییدها
          </Link>
        )}
        <p>
          {coach
            ? 'تحلیل جلسه را مستقیم ثبت کنید. نیازی به ورود یا پاسخ مالک نیست.'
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
          <Link href="/growth">ادامه به مسیر رشد من</Link>
        )}
      </header>
      {id &&
        (!data ? (
          <p>برای فعال شدن پرونده، پایگاه داده باید به‌روز شود.</p>
        ) : data === 'denied' ? (
          <p>برای این فروشگاه دسترسی مربی به جلسه فعال نیست.</p>
        ) : (
          <>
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
              <h2>
                {data.check.level === 'unavailable'
                  ? 'بررسی دستی پرونده'
                  : data.check.level === 'empty'
                    ? 'شروع با مشاهده و گفت‌وگو'
                    : data.check.level === 'limited'
                      ? 'داده محدود برای مقایسه فروش'
                      : 'بررسی دو دوره فروش'}
              </h2>
              <p>
                {data.check.level === 'unavailable'
                  ? 'بررسی داده در دسترس نیست. سوابق و دسترسی‌های پرونده تغییر نکرده‌اند.'
                  : data.check.level === 'empty'
                    ? 'یک نمونه واقعی از جلسه یا محیط کار بنویسید. اقدام، مسئول و معیار موفقیت را تعیین کنید و مشخص کنید از فردا چه چیزی ثبت شود.'
                    : data.check.level === 'limited'
                      ? 'فعلاً از مشاهدات و نمونه‌های واقعی استفاده کنید. برای مقایسه، در هر دوره ۲۸ روزه دست‌کم ۱۰ فاکتور در ۴ روز متفاوت با مجموع فروش مثبت لازم است.'
                      : 'دو دوره ۲۸ روزه کامل تا پایان دیروز مقایسه شده‌اند. تغییرات فروش می‌تواند از تعطیلی، ثبت ناقص یا فصل خرید باشد.'}
              </p>
              {coach && data.check.level === 'comparable' && (
                <>
                  <h3>هشدارهای کیمیاگر</h3>
                  {!!data.check.missing.length && <p>بررسی نشد · {data.check.missing.join('، ')}</p>}
                  <small>
                    این نشانه‌ها را پیش از ثبت بررسی کنید. موارد خصوصی پس از ثبت فقط برای شما نمایش داده
                    می‌شوند.
                  </small>
                  {!data.check.alerts.length && <p>در داده‌های قابل بررسی هشداری دیده نشد.</p>}
                  {data.check.alerts.map((a) => {
                    const existing = data.rows.find(
                      (r) => r.body.stage !== 'closed' && classify(r.body) === a.topic,
                    );
                    return (
                      <details key={a.title}>
                        <summary>{a.title}</summary>
                        <p>{a.example}</p>
                        <p>{a.action}</p>
                        {existing ? (
                          <a href={'#issue-' + existing.id}>مشاهده مسئله باز مرتبط · {existing.body.title}</a>
                        ) : (
                          data.edit && (
                            <details>
                              <summary>بررسی و ثبت در پرونده</summary>
                              <Editor
                                coach
                                alert={a}
                                save={save.bind(null, id, true, '', 0, c.sub, 'alert')}
                              />
                            </details>
                          )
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
              <summary>معرفی اولیه کسب‌وکار (اختیاری)</summary>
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
              {data.edit && !data.introductions.some((r) => r.mine) && (
                <Editor coach={coach} intro save={save.bind(null, id, coach, '', 0, c.sub, 'intro')} />
              )}
              {!data.edit && !data.introductions.length && <p>هنوز معرفی مشترکی ثبت نشده است.</p>}
            </details>
            {data.edit ? (
              <details
                key={id + ':' + data.rows.length}
                className={'card card-body ' + css.add}
                open={!saved && !data.rows.length}
              >
                <summary>{coach ? 'ثبت تحلیل مربی یا ورود گزارش' : 'ثبت مسئله جدید'}</summary>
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
