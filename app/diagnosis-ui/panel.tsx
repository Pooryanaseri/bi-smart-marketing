import Link from 'next/link';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faToman } from '@/lib/format';
import { claimsFor, mySupportStores } from '@/modules/support';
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
    body = readFinding(f);
  } catch (e) {
    return (e as Error).message;
  }
  try {
    const count = await withTenant(coach ? claimsFor(c, store) : c, async (db) => {
      const values = [body, f.get('shared') === 'on'];
      const result = id
        ? await db.query(
            'update public.business_findings set body=$1,shared=$2,revision=revision+1 where seller_id=app.current_seller_id() and id=$3 and revision=$4 and author=app.current_user_id()',
            [...values, id, revision],
          )
        : await db.query('insert into public.business_findings(body,shared) values ($1,$2)', values);
      return result.rowCount;
    });
    if (!count) return 'این نوشته تغییر کرده یا دسترسی ندارید. صفحه را تازه کنید.';
  } catch {
    return 'ثبت نشد. دسترسی ورود اطلاعات و اتصال را بررسی کنید.';
  }
  for (const p of ['/', '/support', '/growth', '/assistant', ownerPath, coachPath]) revalidatePath(p);
  redirect(path(store, coach) + (coach ? '&' : '?') + 'saved=1#records');
}

function Summary({ top }: { top: NonNullable<ReturnType<typeof priority>> }) {
  const b = top.first.body;
  return (
    <section className={css.summary}>
      <small>اولویت بررسی</small>
      <strong>{b.title}</strong>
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
        شناخت کسب‌وکار و ثبت مسئله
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
      {b.due && <p>تاریخ مرور · {faDate(b.due)}</p>}
      {row.mine && edit && (
        <details>
          <summary>ویرایش، تغییر دسترسی یا ثبت نتیجه</summary>
          <Editor
            row={row}
            coach={coach}
            save={save.bind(null, store, coach, row.id, row.revision, author)}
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
        return result ? { ...result, edit } : null;
      })
    : null;
  return (
    <main className={'shell ' + css.content}>
      <header className={css.intro}>
        <Link href={coach ? '/support' : '/'}>{coach ? 'میز مربی' : 'امروز'}</Link>
        <h1>{chosen ? 'پروندهٔ ' + chosen.name : 'شناخت و عارضه‌یابی کسب‌وکار'}</h1>
        <p>
          {coach
            ? 'تحلیل جلسه را مستقیم ثبت کنید. نیازی به ورود یا پاسخ مالک نیست.'
            : 'معرفی کسب‌وکار و بیان مشکلات اختیاری است. می‌توانید این مرحله را رد کنید و بعداً برگردید.'}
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
            {data.edit ? (
              <details
                key={id + ':' + data.rows.length}
                className={'card card-body ' + css.add}
                open={!saved && !data.rows.length}
              >
                <summary>
                  {coach ? 'ثبت تحلیل مربی یا ورود گزارش' : 'معرفی کسب‌وکار یا ثبت مسئله جدید'}
                </summary>
                <p>
                  برای هر موضوع یک نوشته ثبت کنید. ثبت مسئله، هدف مالی را تغییر نمی‌دهد و به معنی تأیید مالک
                  نیست.
                </p>
                <Editor key={id} coach={coach} save={save.bind(null, id, coach, '', 0, c.sub)} />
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
              <h2>مسائل و برنامه پیگیری</h2>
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
              {data.rows.map((row) => (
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
