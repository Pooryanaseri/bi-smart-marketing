import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faDec, faInt } from '@/lib/format';
import { pct } from '@/lib/goal.mjs';
import { DAYS_FA, heatmap, type HeatCell } from '@/lib/heatmap.mjs';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const PERIODS = [30, 90, 180, 365];
const hourFa = (h: number) => `${faInt(h)}`;
const slot = (c: HeatCell) => `${DAYS_FA[c.day]} ساعت ${faInt(c.hour)} تا ${faInt(c.hour + 1)}`;

/**
 * «ساعت‌های شلوغ» (0151): net profit per week by day and hour, from valid invoices; the best slots (people at the
 * counter, stock on the shelf, be online), the quiet ones (restock, calls, posts), and how concentrated the week is.
 */
export default async function HoursPage({ searchParams }: { searchParams: Promise<{ d?: string }> }) {
  const claims = await getSessionClaims('/hours');
  if (!claims) redirect('/');
  const asked = Number((await searchParams).d);
  const days = PERIODS.includes(asked) ? asked : 90;
  const asOf = analyticsAsOf();
  const data = await withTenant(claims, async (db) => (await db.query('SELECT public.sales_heatmap($1::date, $2) AS h', [asOf, days])).rows[0].h);
  const h = heatmap(data);
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>ساعت‌های شلوغ</h1>
          <div className="muted">سود خالص هر روز هفته و هر ساعت، میانگین یک هفته در {faInt(days)} روز اخیر؛ فقط فاکتورهای معتبر</div>
        </div>
      </header>
      <nav className="goal-tabs" aria-label="بازه">
        {PERIODS.map((d) => <FilterLink key={d} href={`/hours?d=${d}`} className="btn" aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</FilterLink>)}
      </nav>

      {h.hours.length === 0 ? <p className="muted">در این بازه فروشی ثبت نشده است.</p> : (
        <>
          <section aria-labelledby="say-h" style={{ display: 'grid', gap: 8 }}>
            <div className="section-head"><h2 id="say-h" style={{ margin: 0 }}>چه می‌گوید</h2></div>
            <ul style={{ margin: 0, paddingInlineStart: 18, display: 'grid', gap: 6 }}>
              {h.best.length > 0 && <li><strong>پرسودترین ساعت‌ها:</strong> {h.best.map((c) => `${slot(c)} (${toman(c.profit)} در هفته)`).join('، ')}.
                <span className="muted"> این ساعت‌ها پشت صندوق نفر کافی بگذارید، کالای پرفروش را پر نگه دارید و در اینستاگرام جواب بدهید.</span></li>}
              <li><strong>آرام‌ترین ساعت‌ها:</strong> {h.quiet.map((c) => `${slot(c)} (${c.invoices > 0 ? faDec(c.invoices)+' فاکتور در هفته' : 'بدون فروش'})`).join('، ')}.
                <span className="muted"> وقت خوبی برای چیدن قفسه، پیام به مشتری‌ها (<Link href="/#calls-h">پیام شخصی امروز</Link>) و آماده کردن پست.</span></li>
              {h.topShare != null && <li><strong>{pct(h.topShare * 100)}</strong> سود هفته در یک‌پنجم ساعت‌ها به دست می‌آید.</li>}
            </ul>
          </section>

          <section aria-labelledby="grid-h" style={{ display: 'grid', gap: 8, marginBlockStart: 16 }}>
            <div className="section-head"><h2 id="grid-h" style={{ margin: 0 }}>جدول روز و ساعت</h2></div>
            <div className="table-wrap">
              <table className="heat">
                <caption className="sr-only">سود خالص در هفته، به تفکیک روز و ساعت</caption>
                <thead><tr><th scope="col">روز / ساعت</th>{h.hours.map((x) => <th key={x} scope="col">{hourFa(x)}</th>)}</tr></thead>
                <tbody>{h.grid.map((row, day) => (
                  <tr key={day}>
                    <th scope="row">{DAYS_FA[day]}</th>
                    {row.map((c) => {
                      const label = `${slot(c)}: سود ${toman(c.profit)}، ${faDec(c.invoices)} فاکتور در هفته`;
                      return <td key={c.hour} className={`heat-${c.level}`} title={label} aria-label={label} />;
                    })}
                  </tr>
                ))}</tbody>
              </table>
            </div>
            <div className="heat-legend muted" aria-hidden>
              کم {[0, 1, 2, 3, 4].map((l) => <span key={l} className={`heat-key heat-${l}`} />)} زیاد
            </div>
            <p className="muted" style={{ margin: 0 }}>رنگ پررنگ‌تر = سود بیشتر نسبت به پرسودترین خانه. روی هر خانه بمانید (یا لمس کنید) تا عددش را ببینید.</p>
          </section>
        </>
      )}
    </main>
  );
}
