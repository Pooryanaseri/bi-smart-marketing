import type { SharedCase } from '@/modules/coaching/cases';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { businessToday } from '@/lib/as-of';
import { claimsFor } from '@/modules/support';
import { faInt, faDate } from '@/lib/format';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';

async function update(form: FormData) {
  'use server';
  await guarded(async () => {
    const op = String(form.get('op'));
    const route = op === 'link' ? '/growth' : op === 'touch' ? '/support' : '/kimia-team';
    const c = await getSessionClaims(route);
    if (!c) redirect('/login');
    const store = String(form.get('store'));
    if (
      (op === 'link' && (c.seller_role !== 'owner' || store !== c.seller_id)) ||
      (op === 'touch' && c.seller_role !== 'support')
    )
      throw new Error('دسترسی ندارید.');
    await withTenant(op === 'touch' ? claimsFor(c, store) : c, (db) =>
      db.query('select public.coach_case_change($1,$2,$3,$4,$5)', [
        op,
        form.get('id'),
        form.get('value'),
        form.get('ref'),
        form.get('revision'),
      ]),
    );
    revalidatePath(route);
    redirect(route + (op === 'link' ? '#human' : '#coach-cases'));
  });
}
const words: Record<string, string> = {
  orders: 'بازگشت مشتری',
  records: 'کیفیت داده',
  basket: 'فروش مکمل',
  margin: 'حفظ سود',
  stock: 'موجودی',
  market: 'جذب مشتری',
  team: 'تیم',
  strategy: 'توسعه بازار',
  other: 'برنامه رشد',
  follow: 'برای اقدام عقب‌افتاده زمان پیگیری مشخص کن',
  verify: 'قبل از بستن پرونده شاهد اجرا را بررسی کن',
  clarify: 'اقدام و معیار موفقیت را با مالک مرور کن',
  pass: 'مهارت تأیید شد',
  retry: 'تمرین مجدد لازم است',
  repeat: 'ادامه',
  adapt: 'اصلاح',
  stop: 'توقف',
};
export function Share({ id, store, revision }: { id: string; store: string; revision: number }) {
  return (
    <form action={update}>
      <input type="hidden" name="op" value="link" />
      <input type="hidden" name="id" value={id} />
      <input type="hidden" name="revision" value={revision} />
      <input type="hidden" name="store" value={store} />
      <label>
        <input type="checkbox" required /> اجازه می‌دهم مربی و تیم مجاز موضوع، موعد، وضعیت و نتیجه تعهد جاری و
        مدیر اپ سود مقایسه‌ای پایلوت را ببینند. یادداشت و فهرست مشتریان خصوصی می‌ماند.
      </label>
      <button className="btn">اتصال پاسخ به تعهد فعلی</button>
    </form>
  );
}
function Choose({
  op,
  id,
  items,
  options,
  label,
}: {
  op: string;
  id: string;
  items: string[];
  options?: SharedCase[];
  label: string;
}) {
  return (
    <form action={update}>
      <input type="hidden" name="op" value={op} />
      <input type="hidden" name="id" value={id} />
      {options && (
        <label>
          پرونده مستقل بعدی
          <select name="ref" required>
            {options.map((o) => (
              <option key={o.id} value={o.id}>
                {words[o.focus]} · {faDate(o.due)} · {o.id.slice(0, 6)}
              </option>
            ))}
          </select>
        </label>
      )}
      <select name="value" aria-label={label} required defaultValue="">
        <option value="" disabled>
          انتخاب کنید
        </option>
        {items.map((i) => (
          <option key={i} value={i}>
            {words[i]}
          </option>
        ))}
      </select>
      <button className="btn">{label}</button>
    </form>
  );
}
export function Cases({
  rows,
  store,
  names,
  admin = false,
}: {
  rows: SharedCase[] | null;
  store?: { seller_id: string; name: string };
  names?: Record<string, string>;
  admin?: boolean;
}) {
  if (!rows) return null;
  if (!rows.length)
    return store ? null : (
      <p className="notice">هنوز مالکی پیگیری تعهد خود را با تیم به اشتراک نگذاشته است.</p>
    );
  const today = businessToday();
  const pending = rows.filter((r) => r.reconsider && r.reconsider <= today && !r.conclusion);
  const closed = rows.filter((r) => r.finished);
  const late = rows.filter((r) => !r.finished && r.due < today);
  return (
    <section className="card card-body">
      <h2>پیگیری تعهدها · {store?.name ?? 'تیم پشتیبانی'}</h2>
      <p>
        {faInt(late.length)} معوق · {faInt(closed.length)} مرور شده · اجرای کامل در{' '}
        {faInt(closed.filter((r) => r.complete).length)} مرور
      </p>
      {!store && (
        <details>
          <summary>اولویت تمرین پشتیبان‌ها</summary>
          {[...new Set(rows.map((r) => r.agent!))].map((id) => {
            const cases = rows.filter((x) => x.agent === id);
            const overdue = cases.filter((x) => !x.finished && x.due < today).length;
            const missing = cases.filter((x) => x.finished && !x.contacted).length;
            const reviewed = cases.filter((x) => x.finished).length;
            return (
              <p key={id}>
                {names?.[id] ?? 'پشتیبان'} · {faInt(overdue)} معوق · {faInt(missing)} بدون پیگیری از{' '}
                {faInt(reviewed)} مرور ·{' '}
                {overdue
                  ? 'اولویت با زمان‌بندی پیگیری است'
                  : missing
                    ? 'تمرین تعیین موعد را پیشنهاد کنید'
                    : cases.some((x) => x.finished && !x.complete)
                      ? 'تمرین روشن‌کردن معیار اجرا را پیشنهاد کنید'
                      : 'نمونه جدید را با شاهد اجرا بررسی کنید'}
              </p>
            );
          })}
        </details>
      )}
      {admin && (
        <details open>
          <summary>تصمیم درباره روش‌های اجرا</summary>
          <p>
            {faInt(pending.length)} تصمیم در انتظار بازبینی ·{' '}
            {faInt(closed.filter((r) => r.conclusion === 'repeat' && r.verified).length)} ادامه با شاهد اجرایی
            در دسترس
          </p>
          <p>
            از {faInt(closed.length)} پرونده مرورشده،{' '}
            {faInt(closed.filter((r) => r.signal === 'above').length)} مورد بالاتر از حداقل سود تعیین‌شده و{' '}
            {faInt(closed.filter((r) => r.signal === 'loss').length)} مورد دارای نشانه زیان است. برای{' '}
            {faInt(closed.filter((r) => !r.signal || r.signal === 'uncertain').length)} مورد نتیجه قطعی
            نداریم.
          </p>
          <p>
            فقط اقدام‌های تکی با دو گروه تصادفی و هزینه ثبت‌شده در جمع مالی می‌آیند. تصمیم مدیر برای تیم ثبت
            می‌شود و برنامه مالک را خودکار تغییر نمی‌دهد.
          </p>
          {[...new Set(closed.map((r) => r.focus))].map((k) => {
            const group = closed.filter((r) => r.focus === k),
              measured = group.filter((r) => r.net != null);
            const net = measured.reduce((s, r) => s + Number(r.net), 0);
            return (
              <p key={k}>
                <b>{words[k]}</b> · {faInt(measured.length)} قابل سنجش از {faInt(group.length)} مرور ·{' '}
                {measured.length ? faInt(net) + ' تومان سود مقایسه‌ای' : 'اثر نامعلوم'} ·{' '}
                {net < 0
                  ? 'زیان مشاهده شده، روش را بازبینی کنید'
                  : measured.length < 5
                    ? 'شواهد محدود'
                    : 'پیش از گسترش، نتایج هر آزمایش را بررسی کنید'}
              </p>
            );
          })}
        </details>
      )}
      {rows.map((r) => {
        const eligible = rows.filter((o) => r.eligible?.includes(o.id));
        const later = rows.filter(
          (o) =>
            o.agent === r.agent &&
            o.id !== r.id &&
            o.finished &&
            o.contacted &&
            Date.parse(o.contacted) <= Date.parse(o.finished) &&
            r.assigned &&
            Date.parse(o.linked) > Date.parse(r.assigned),
        );
        return (
          <details key={r.id} open={!r.finished && r.due < today}>
            <summary>
              {r.agent ? (names?.[r.agent] ?? 'پشتیبان') + ' · ' : ''}
              {words[r.focus]} · {faDate(r.due)} ·{' '}
              {r.finished ? (r.complete ? 'اجرای کامل' : 'اجرای ناقص') : r.due < today ? 'معوق' : 'در جریان'}{' '}
              · {r.id.slice(0, 6)}
            </summary>
            <p>
              {r.next ? 'تصمیم مالک برای مرحله بعد · ' + words[r.next] : 'در انتظار مرور مالک'}{' '}
              {r.contacted ? ' · پیگیری شد ' + faDate(r.contacted) : ' · بدون پیگیری'}
            </p>
            {!r.finished && (
              <p>
                {r.due < today
                  ? 'موعد گذشته است. مانع اجرا را با مالک بررسی و زمان مرور را مشخص کنید.'
                  : !r.contacted
                    ? 'معیار موفقیت و موعد را با مالک مرور کنید.'
                    : 'در موعد مرور، شواهد اجرا را بررسی کنید.'}
              </p>
            )}
            {r.finished && !r.complete && <p>قبل از تکرار روش، مانع اجرای ناقص را بررسی کنید.</p>}
            {store && !r.contacted && !r.finished && (
              <form action={update}>
                <input type="hidden" name="op" value="touch" />
                <input type="hidden" name="id" value={r.id} />
                <input type="hidden" name="store" value={store.seller_id} />
                <button className="btn">پیگیری با مالک انجام شد</button>
              </form>
            )}
            {r.drill ? (
              <p>
                تمرین تا {faDate(r.drillDue!)} · {words[r.drill]} ·{' '}
                {r.assessment ? words[r.assessment] : r.drillDue! < today ? 'موعد گذشته' : 'منتظر بررسی'}
              </p>
            ) : (
              !store && (
                <Choose
                  op="train"
                  id={r.id}
                  items={['follow', 'verify', 'clarify']}
                  label="تعیین تمرین یک‌هفته‌ای"
                />
              )
            )}
            {!store &&
              r.drill &&
              !r.assessment &&
              (later.length ? (
                <Choose
                  op="assess"
                  id={r.id}
                  options={later}
                  items={['pass', 'retry']}
                  label="ثبت ارزیابی تمرین"
                />
              ) : (
                <p>بعد از تعیین تمرین، یک تعهد جدید همین پشتیبان باید پیگیری و مرور شود.</p>
              ))}
            {admin && r.net != null && (
              <p>
                برآورد سود مقایسه‌ای {faInt(r.net)} تومان ·{' '}
                {r.signal === 'above'
                  ? 'کران پایین از حداقل تعیین‌شده بالاتر است'
                  : r.signal === 'loss'
                    ? 'نشانه زیان در بازه آزمایش'
                    : 'شواهد کافی برای گسترش نداریم'}
              </p>
            )}
            {r.policy && (
              <p>
                تصمیم مدیر · {words[r.policy]} · بازبینی {faDate(r.reconsider!)}{' '}
                {r.conclusion ? ' · ' + words[r.conclusion] : ''}
              </p>
            )}
            {admin && r.finished && !r.policy && (
              <Choose
                id={r.id}
                op="decide"
                items={['repeat', 'adapt', 'stop']}
                label="ثبت تصمیم و بازبینی ۱۴ روز دیگر"
              />
            )}
            {admin && r.reconsider && r.reconsider <= today && !r.conclusion && (
              <>
                <p>
                  برای تأیید ادامه، یک تعهد جدید پس از تصمیم مدیر در همین فروشگاه، موضوع و پشتیبان با پیگیری و
                  اجرای کامل و بدون زیان ثبت‌شده لازم است. این شاهد فقط اجرای فرایند را تأیید می‌کند.
                </p>
                {eligible.length > 0 ? (
                  <Choose
                    id={r.id}
                    op="revisit"
                    items={['repeat']}
                    options={eligible}
                    label="ادامه با شاهد جدید"
                  />
                ) : (
                  <p>پرونده واجد شرایط در دسترس نیست.</p>
                )}
                <Choose id={r.id} op="revisit" items={['adapt', 'stop']} label="ثبت اصلاح یا توقف" />
              </>
            )}
          </details>
        );
      })}
    </section>
  );
}
