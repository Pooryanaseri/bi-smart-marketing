import Link from 'next/link';
import { faInt } from '@/lib/format';
import { SEGMENT_META, SEGMENT_ORDER, type GroupBounds, type GroupsPreview } from '@/modules/customer-intelligence';
import { customerGroupsAction } from '../../actions';
import { FilterLink } from '../../filter-link';

/**
 * «گروه‌بندی مشتری‌های شما» (0167): the owner sets the groups' boundaries in plain words, sees how many customers each
 * group gets before saving («ببین چه می‌شود», a GET to /customers/groups), and saves (the groups change at once). Staff
 * see them. Its own page, not a fold of /customers: with it there, a tap on a group often left /customers unchanged.
 */
export function GroupsForm({ bounds, preview, owner, saved, error, measured = null }: {
  bounds: GroupBounds; preview: GroupsPreview | null; owner: boolean; saved: boolean; error: string | null;
  measured?: { at_risk: number; churned: number; gaps: number; customers: number; p80: number; p95: number } | null;
}) {
  const fa = (n: number) => n.toLocaleString('fa-IR', { useGrouping: false });
  const field = (name: string, label: string, value: number, min: number, max: number, unit: string) => (
    <label style={{ display: 'grid', gap: 4 }}>{label}
      <span className="inline-form" style={{ gap: 6 }}>
        <input name={name} type="text" inputMode="numeric" pattern="[0-9۰-۹]{1,4}" title={`عددی از ${fa(min)} تا ${fa(max)}`}
          defaultValue={fa(value)} required disabled={!owner}
          style={{ inlineSize: 90, flex: 'none' }} />
        <span className="muted">{unit}</span>
      </span>
    </label>
  );
  return (
    <section className="card" id="groups"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
        {saved && <p className="notice" role="status" style={{ margin: 0 }}>ذخیره شد؛ گروه‌ها همین حالا با مرزهای شما چیده شدند. <Link href="/customers">دیدن گروه‌ها</Link></p>}
        {error && <p className="notice danger-notice" role="alert" style={{ margin: 0 }}>{error}</p>}
        <p className="muted" style={{ margin: 0 }} data-no-clamp>
          هر مشتری دقیقاً در یکی از پنج گروه است و به همین ترتیب سنجیده می‌شود: اول «رفته»، بعد «در حال رفتن»، بعد «مشتری ویژه»،
          بعد «تازه‌وارد» و بقیه «فرصت رشد». مقدار اولیه از نوع کسب‌وکار شما آمده؛ هر طور که مشتری‌هایتان را می‌شناسید عوض کنید.
          اول «ببین چه می‌شود» را بزنید تا تعداد هر گروه را ببینید؛ تا «ذخیره» نزنید چیزی عوض نمی‌شود.
        </p>
        {measured && (measured.at_risk !== bounds.atRisk || measured.churned !== bounds.churned) && (
          <p className="notice" style={{ margin: 0 }} data-no-clamp>
            از فروش خودتان: {faInt(measured.gaps)} بار خرید دوباره از {faInt(measured.customers)} مشتری نشان می‌دهد ۸۰٪ مشتری‌ها تا {faInt(measured.p80)} روز
            و ۹۵٪ تا {faInt(measured.p95)} روز دوباره خریده‌اند؛ پس پیشنهاد: «در حال رفتن» بعد از {faInt(measured.at_risk)} روز و «رفته» بعد از {faInt(measured.churned)} روز.{' '}
            <FilterLink href={`/customers/groups?pv=1&ar=${measured.at_risk}&ch=${measured.churned}&fh=${bounds.fHigh}&nm=${bounds.newMax}&tp=${bounds.topPct}`}>ببین با این عددها چه می‌شود</FilterLink>
          </p>
        )}
        <form method="get" action="/customers/groups" style={{ display: 'grid', gap: 12 }}>
          <input type="hidden" name="pv" value="1" />
          <div className="grid-2" style={{ gap: 12 }}>
            {field('ar', 'مشتری «در حال رفتن» است وقتی', bounds.atRisk, 7, 730, 'روز از آخرین خریدش گذشته باشد')}
            {field('ch', 'مشتری «رفته» است وقتی', bounds.churned, 8, 1095, 'روز از آخرین خریدش گذشته باشد')}
            {field('fh', '«مشتری ویژه» دست‌کم', bounds.fHigh, 2, 50, 'بار در دوره تحلیل خریده باشد')}
            {field('tp', 'و از نظر مبلغ خرید جزو', bounds.topPct, 5, 50, 'درصدِ بالای مشتری‌ها باشد')}
            {field('nm', '«تازه‌وارد» یعنی تا', bounds.newMax, 1, 10, 'خرید (و هنوز نرفته)')}
          </div>
          {owner ? (
            <div className="inline-form">
              <button type="submit" className="btn">ببین چه می‌شود</button>
              <button type="submit" formAction={customerGroupsAction} className="btn btn-primary">ذخیره</button>
              {preview && <FilterLink href="/customers/groups" className="muted">برگشت به مقدار فعلی</FilterLink>}
            </div>
          ) : <p className="muted" style={{ margin: 0 }}>مرز گروه‌ها را مالک فروشگاه تعیین می‌کند.</p>}
        </form>
        {preview && (
          <div className="table-wrap">
            <table className="table-stack">
              <caption className="muted">اگر این مرزها ذخیره شود (روی {faInt(Object.values(preview.now).reduce((a, n) => a + Number(n ?? 0), 0))} مشتری آخرین تحلیل)</caption>
              <thead><tr><th scope="col">گروه</th><th scope="col">الان</th><th scope="col">با این مرزها</th></tr></thead>
              <tbody>
                {SEGMENT_ORDER.map((s) => {
                  const a = Number(preview.now[s] ?? 0), b = Number(preview.new[s] ?? 0);
                  return (
                    <tr key={s}><td>{SEGMENT_META[s].label}</td><td>{faInt(a)}</td>
                      <td>{a === b ? faInt(b) : <b>{faInt(b)} ({faInt(Math.abs(b - a))} {b > a ? 'بیشتر' : 'کمتر'})</b>}</td></tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </div></section>
  );
}
