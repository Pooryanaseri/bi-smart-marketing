import {RealGrowth} from '../real-growth';
import { forecastGate } from '@/lib/growth-evidence';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { FLAG_FA } from '@/lib/ml/calendar.mjs';
import { faDate, faDec, faInt, faPct, faToman, faTomanCompact } from '@/lib/format';
import { parseAmount } from '@/modules/wallet';
import { getOpenInsights } from '@/modules/insights';
import { Details, Finding, Findings } from '../finding';
import { insightCards } from '../insight-findings';
import {
  type BacktestRow, choiceFa, getBuyPlan, getStockoutReport, getEventEffect, getForecastAccuracy, getLatestForecast, getNames, getReorderPoints, getRestockSignals, getSeasonalProfile, getWeekly,
  METHOD_FA, NO_AHEAD_FA, SEASON_FA, SIGNAL_FA,
} from '@/modules/forecast';

export const dynamic = 'force-dynamic';

const W = 720, H = 230, PAD = { top: 22, right: 12, bottom: 26, left: 44 };

/** Weekly revenue: actuals, then the forecast with its 80% band. Server-rendered SVG; the table below has every number. */
function ForecastChart({ actual, forecast }: { actual: { week_start: string; value: number }[]; forecast: { week_start: string; yhat: number; lo: number; hi: number }[] }) {
  const n = actual.length + forecast.length;
  const max = Math.max(1, ...actual.map((a) => a.value), ...forecast.map((f) => f.hi)) * 1.05;
  const iw = W - PAD.left - PAD.right, ih = H - PAD.top - PAD.bottom;
  const x = (i: number) => PAD.left + (n <= 1 ? iw / 2 : (i / (n - 1)) * iw);
  const y = (v: number) => PAD.top + ih - (Math.max(0, v) / max) * ih;
  const a0 = actual.length;
  const line = (pts: [number, number][]) => pts.map(([px, py], i) => `${i ? 'L' : 'M'}${px.toFixed(1)},${py.toFixed(1)}`).join(' ');
  const band = forecast.length
    ? `${line(forecast.map((f, i) => [x(a0 + i), y(f.hi)]))} ${forecast.map((f, i) => [x(a0 + forecast.length - 1 - i), y(forecast[forecast.length - 1 - i].lo)]).map(([px, py]) => `L${px.toFixed(1)},${py.toFixed(1)}`).join(' ')} Z`
    : '';
  return (
    <svg viewBox={`0 0 ${W} ${H}`} role="img" aria-label="فروش هفتگی و پیش‌بینی" direction="ltr" style={{ width: '100%', height: 'auto', direction: 'ltr' }}>
      {[0, 0.5, 1].map((t) => (
        <g key={t}>
          <line x1={PAD.left} x2={W - PAD.right} y1={y(t * max)} y2={y(t * max)} stroke="var(--border)" />
          <text x={PAD.left - 6} y={y(t * max) + 4} fontSize="11" textAnchor="end" fill="var(--text-2)">{faDec(Math.round((t * max) / 1e5) / 10)}</text>
        </g>
      ))}
      <text x={PAD.left - 6} y={12} fontSize="10" textAnchor="start" fill="var(--text-2)">میلیون تومان</text>
      {band && <path d={band} fill="var(--series-2)" opacity="0.18" />}
      <path d={line(actual.map((a, i) => [x(i), y(a.value)]))} fill="none" stroke="var(--series-1)" strokeWidth="2" />
      {forecast.length > 0 && <path d={line([[x(a0 - 1), y(actual[a0 - 1]?.value ?? 0)], ...forecast.map((f, i) => [x(a0 + i), y(f.yhat)] as [number, number])])}
        fill="none" stroke="var(--series-2)" strokeWidth="2" strokeDasharray="5 4" />}
      <line x1={x(a0 - 0.5)} x2={x(a0 - 0.5)} y1={PAD.top} y2={PAD.top + ih} stroke="var(--text-2)" strokeDasharray="2 3" />
      <text x={x(a0 - 0.5) - 4} y={H - 8} fontSize="10" textAnchor="end" fill="var(--text-2)">گذشته</text>
      <text x={x(a0 - 0.5) + 4} y={H - 8} fontSize="10" fill="var(--text-2)">پیش‌بینی</text>
    </svg>
  );
}

function BacktestTable({ rows, label }: { rows: BacktestRow[]; label: (b: BacktestRow) => string }) {
  return (
    <div className="table-wrap"><table className="table-stack">
      <thead><tr><th>{'سری'}</th><th>روش</th><th className="num">خطای نسبی (WAPE)</th><th className="num">MASE</th><th className="num">سوگیری</th><th>انتخاب</th></tr></thead>
      <tbody>{rows.map((b, i) => (
        <tr key={i}><td>{label(b)}</td><td>{METHOD_FA[b.method] ?? b.method}</td>
          <td className="num">{b.wape == null ? '—' : faPct(b.wape)}</td><td className="num">{b.mase == null ? '—' : faDec(b.mase)}</td>
          <td className="num">{b.bias == null ? '—' : faPct(b.bias)}</td><td>{b.chosen ? '✓ انتخاب‌شده' : (b.detail.unavailable ? 'داده کافی نیست' : '')}</td></tr>
      ))}</tbody>
    </table></div>
  );
}

const METRIC_FA: Record<string, string> = { revenue: 'درآمد', net_profit: 'سود خالص', units: 'تعداد' };

/** Sales forecast (PDF §21), restock signal and seasonal analysis (PDF §6). */
export default async function ForecastPage({ searchParams }: { searchParams: Promise<{ cash?: string | string[] }> }) {
  const claims = await getSessionClaims('/forecast');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const param = (await searchParams).cash;
  const rawCash = typeof param === 'string' ? param.trim() : '';
  const cashN = rawCash ? parseAmount(rawCash) : NaN;
  const invalidCash = Array.isArray(param) || (!!rawCash && !Number.isFinite(cashN));
  const cash = invalidCash ? 0 : rawCash ? cashN : null;
  const d = await withTenant(claims, async (db) => ({
    run: await getLatestForecast(db, asOf), actual: await getWeekly(db, asOf, 'seller', 'revenue', 26), names: await getNames(db),
    restock: await getRestockSignals(db, asOf), reorder: await getReorderPoints(db), seasons: await getSeasonalProfile(db, asOf), events: await getEventEffect(db, asOf),
    accuracy: await getForecastAccuracy(db, asOf), buy: await getBuyPlan(db, asOf, cash), insights: await getOpenInsights(db),
    // 0197: sales lost to empty shelves (the owner and the supporter)
    lost: seesOwnerViews(claims) ? await getStockoutReport(db, asOf) : null,
  }));
  const buyIn = d.buy.filter((l) => l.in_cash_limit);
  const why = d.buy.find((l) => l.ahead_qty === 0 && l.evidence.no_ahead_reason)?.evidence.no_ahead_reason ?? null;
  const run = d.run;
  const sellerF = (m: string) => run?.forecasts.filter((f) => f.scope === 'seller' && f.metric === m) ?? [];
  const rev = sellerF('revenue'), profit = sellerF('net_profit'), units = sellerF('units');
  const chosen = (scope: string, metric: string, id: string | null = null) => run?.backtests.find((b) => b.scope === scope && b.metric === metric && b.scope_id === id && b.chosen);
  const revChoice = chosen('seller', 'revenue');
  const sum = (xs: { yhat: number }[], k = 4) => xs.slice(0, k).reduce((s, f) => s + f.yhat, 0);
  const cats = [...new Set(run?.backtests.filter((b) => b.scope === 'category').map((b) => b.scope_id as string) ?? [])];
  const seasonCats = [...new Set(d.seasons.map((s) => s.category_id as string))];
  const shortfalls = d.restock.filter((r) => r.signal !== 'covered');
  const owner = claims.seller_role === 'owner';
  // a forecast is a finding only when its back-test says it is usable (error under 30% of sales)
  const gate=(metric:string)=>forecastGate(asOf,run?.as_of??'',chosen('seller',metric)?.wape,sellerF(metric).map(f=>f.yhat));
  const usable = !gate('revenue');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>پیش‌بینی فروش و فصل</h1>
          <div className="muted">{run ? `پیش‌بینی ${faDate(run.as_of)} · هفته شنبه تا جمعه · فقط فاکتورهای معتبر` : 'هنوز پیش‌بینی‌ای ساخته نشده است'}</div>
        </div>
        <div className="topbar-actions"><Link href="/models" className="btn">مدل‌ها</Link></div>
      </header>
      <RealGrowth claims={claims} mode="forecast" />

      {run && <section className="card card-body"><strong>اعتبار پیش‌بینی چهار هفته</strong>
        {['revenue','net_profit','units'].map(m=><p key={m}>{METRIC_FA[m]} · {gate(m) || 'قابل بررسی برای برنامه‌ریزی'} · خطای گذشته {chosen('seller',m)?.wape==null?'نامشخص':faPct(chosen('seller',m)!.wape)}</p>)}
        <small>برای سری‌هایی با هشدار، پیش از خرید یا تعهد نقدی، سفارش واقعی و موجودی را کنترل کنید. خطای گذشته سقف خطای آینده نیست.</small></section>}
      <Findings id="find-h"  empty="یافته قابل اتکایی از پیش‌بینی نداریم. فهرست پیشنهادی تأمین را جداگانه با موجودی و سفارش‌های واقعی مقایسه کنید.">
        {[
          ...insightCards(d.insights, ['buy_plan'], owner, '/forecast'),
          usable && (
            <Finding key="rev" title="فروش ۴ هفته آینده"
              data={`${faInt(d.actual.length)} هفته فروش گذشته`}
              analysis={`حدود ${faTomanCompact(sum(rev))} فروش با خطای وزنی ${faPct(revChoice!.wape)} در آزمون گذشته.`}
              action="پیش از خرید، بازه پیش‌بینی را با موجودی و سفارش‌های قطعی مقایسه کنید" />
          ),
        ]}
      </Findings>


      {d.lost && (
        <Details id="stockouts-h" title="فروشی که با تمام شدن کالا از دست رفت" extra={<span className="muted">{d.lost.products > 0 ? `${faInt(d.lost.products)} کالا · ${faTomanCompact(d.lost.lost_90)} سود در ۹۰ روز` : 'چیزی پیدا نشد'}</span>}>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            {d.lost.products === 0 ? <p style={{ margin: 0 }}>در ۹۰ روز اخیر کالایی پیدا نشد که تمام شده باشد و فروشش از دست رفته باشد.</p> : (
              <div className="table-wrap"><table className="table-stack">
                <thead><tr><th scope="col">کالا</th><th scope="col">روزهای تمام</th><th scope="col">فروش روزانه</th><th scope="col">سود هر عدد</th><th scope="col">سود از دست‌رفته</th></tr></thead>
                <tbody>{d.lost.items.slice(0, 15).map((x) => (
                  <tr key={x.sku}>
                    <td>{x.product} <bdi dir="ltr" className="muted">{x.sku}</bdi>{x.out_now && <div><span className="badge warning">همین حالا تمام است</span></div>}</td>
                    <td>{faInt(x.out_days)}{x.last_out && <div className="muted">آخرین: {faDate(x.last_out)}</div>}</td>
                    <td>{faDec(x.velocity)}</td>
                    <td>{faToman(x.unit_profit)}</td>
                    <td>{faToman(x.lost)}</td>
                  </tr>
                ))}</tbody>
              </table></div>
            )}
            <p className="muted" style={{ margin: 0 }}>
              روز تمام یعنی کالا از صبح تا شب موجودی نداشت. سود از دست‌رفته = روزهای تمام × فروش روزانه همان کالا در روزهایی که موجود بود × سود هر عدد (از فاکتورهای خودش).
              فقط کالاهایی حساب شده‌اند که ورود کالایشان ثبت شده و موجودی‌شان هیچ‌وقت منفی نشده؛ وگرنه صفر بودن موجودی معنایی ندارد. در «هدف سود» نیمی از آن فرض شده است.
            </p>
          </div></div>
        </Details>
      )}

      <Details id="buy-h" title="برنامه خرید این هفته" extra={<><span className="muted">{d.buy.length ? `${faInt(buyIn.length)} قلم · ${faTomanCompact(buyIn.reduce((t, l) => t + l.cash_needed, 0))}${cash !== null ? ` از ${faTomanCompact(cash)}` : ''} · صرفه‌جویی خرید جلوتر ${faTomanCompact(buyIn.reduce((t, l) => t + l.expected_saving, 0))}` : 'خریدی لازم نیست'}</span></>}>
        {seesOwnerViews(claims) && <Link href={cash ? `/goal/decisions?purchase=${cash}#purchase-goal` : "/goal/decisions#purchase-goal"}>مقایسه اولویت خرید با هدف درآمد</Link>}
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <form method="get" className="inline-form">
            <label htmlFor="cash">نقدینگی این هفته برای خرید (تومان؛ خالی = بدون سقف)</label>
            <input id="cash" name="cash" inputMode="numeric" defaultValue={rawCash} style={{ inlineSize: 160 }} />
            <button type="submit" className="btn">حساب کن</button>
          </form>
          {invalidCash && <p role="status">مبلغ خرید را با عدد و به تومان وارد کنید. تا اصلاح مبلغ، بودجه صفر منظور شده است.</p>}
          {d.buy.length > 0 && (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">موجودی</th><th scope="col">فروش هفتگی</th><th scope="col">لازم</th><th scope="col">خرید جلوتر</th><th scope="col">پول لازم</th><th scope="col">صرفه‌جویی</th><th scope="col">در سقف</th></tr></thead>
              <tbody>{d.buy.map((l) => (
                <tr key={l.product_id}>
                  <td>{l.product_name} <bdi dir="ltr" className="muted">{l.sku}</bdi></td>
                  <td>{faInt(l.on_hand)}{l.cover_weeks != null && <div className="muted">{faDec(l.cover_weeks)} هفته</div>}</td>
                  <td>{faDec(l.weekly_demand)} <span className="muted">({l.demand_source === 'forecast' ? 'پیش‌بینی' : 'سرعت فروش'})</span></td>
                  <td>{faInt(l.need_qty)}</td>
                  <td>{l.ahead_qty ? <>{faInt(l.ahead_qty)} <span className="muted">({faInt(l.ahead_months)} ماه)</span></> : '—'}</td>
                  <td>{faToman(l.cash_needed)}</td>
                  <td>{l.expected_saving ? faTomanCompact(l.expected_saving) : '—'}</td>
                  <td>{l.in_cash_limit ? 'بله' : 'نه'}</td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
          <p className="muted" style={{ margin: 0 }}>
            «لازم» موجودی را به پوشش {faInt(d.buy[0]?.evidence.cover_days ?? 14)} روز به‌اضافه {faInt(d.buy[0]?.evidence.lead_days ?? 7)} روز زمان رسیدن کالا می‌رساند.
            «خرید جلوتر» یک یا دو ماه فروش است، فقط وقتی قیمت‌های خود فروشگاه (شاخص قیمت) ماهانه تندتر از هزینه نگهداری موجودی بالا می‌روند، فروش رو به کاهش نیست و کالا کم‌فروش یا راکد نیست.
            با سقف نقدینگی، اول همه «لازم»ها (کم‌پوشش‌ترها اول) و بعد خرید جلوتر با بیشترین صرفه‌جویی به‌ازای هر تومان.
            {why && <> اکنون خرید جلوتر پیشنهاد نمی‌شود: {NO_AHEAD_FA[why] ?? why}.</>} هیچ سفارشی خودکار ثبت نمی‌شود.
          </p>
        </div></div>
      </Details>

      {!run ? (
        <p className="notice">پیش‌بینی هفتگی هنوز اجرا نشده است.</p>
      ) : (
        <>
          <Details id="f-h" title="درآمد هفتگی: ۲۶ هفته گذشته و ۱۲ هفته آینده" extra={<><span className="muted">روش: {METHOD_FA[revChoice?.method ?? ''] ?? '—'}</span></>}>
            <div className="kpi-grid">
              <div className="kpi kpi-tile"><div className="kpi-label">درآمد ۴ هفته آینده</div><div className="kpi-value">{gate('revenue')?'نامطمئن':faTomanCompact(sum(rev))}</div>
                <div className="kpi-note">بازه ۸۰٪: {faTomanCompact(rev.slice(0, 4).reduce((s, f) => s + f.lo, 0))} تا {faTomanCompact(rev.slice(0, 4).reduce((s, f) => s + f.hi, 0))}</div></div>
              <div className="kpi kpi-tile"><div className="kpi-label">سود خالص ۴ هفته آینده</div><div className="kpi-value">{gate('net_profit')?'نامطمئن':faTomanCompact(sum(profit))}</div>
                <div className="kpi-note">{METHOD_FA[chosen('seller', 'net_profit')?.method ?? ''] ?? ''}</div></div>
              <div className="kpi kpi-tile"><div className="kpi-label">تعداد فروش ۴ هفته آینده</div><div className="kpi-value">{gate('units')?'نامطمئن':faInt(Math.round(sum(units)))}</div>
                <div className="kpi-note">{METHOD_FA[chosen('seller', 'units')?.method ?? ''] ?? ''}</div></div>
              <div className="kpi kpi-tile"><div className="kpi-label">خطای آزمون گذشته</div><div className="kpi-value">{revChoice?.wape == null ? '—' : faPct(revChoice.wape)}</div>
                <div className="kpi-note">میانگین خطای نسبی پیش‌بینی ۱ تا ۴ هفته از ۸ نقطه شروع اخیر</div></div>
            </div>
            <div className="card"><div className="card-body"><ForecastChart actual={d.actual} forecast={rev} /></div></div>
            {revChoice && <p className="muted">{choiceFa(revChoice, run.backtests.filter((b) => b.scope === 'seller' && b.metric === 'revenue'))} بازه ۸۰٪ از خطاهای همین روش در آزمون گذشته ساخته شده، نه از فرض. این پیش‌بینی برای برنامه‌ریزی است و در هیچ پیامی به مشتری ادعا نمی‌شود.</p>}
            <details className="evidence"><summary>جدول ۱۲ هفته</summary>
              <div className="table-wrap"><table className="table-stack">
                <thead><tr><th>هفته از</th><th className="num">درآمد</th><th className="num">بازه ۸۰٪</th><th className="num">سود خالص</th><th className="num">تعداد</th></tr></thead>
                <tbody>{rev.map((f, i) => (
                  <tr key={f.week_start}><td>{faDate(f.week_start)}</td><td className="num">{faTomanCompact(f.yhat)}</td>
                    <td className="num">{faTomanCompact(f.lo)} تا {faTomanCompact(f.hi)}</td>
                    <td className="num">{profit[i] ? faTomanCompact(profit[i].yhat) : '—'}</td><td className="num">{units[i] ? faInt(Math.round(units[i].yhat)) : '—'}</td></tr>
                ))}</tbody>
              </table></div>
            </details>
          </Details>

          <Details id="r-h" title="موجودی در برابر تقاضای ۴ هفته آینده" extra={<><span className="muted">{d.restock.length === 0 ? 'بدون پیش‌بینی' : shortfalls.length ? `${faInt(shortfalls.length)} کالا نیاز به بررسی` : 'همه کالاهای پیش‌بینی‌شده پوشش دارند'}</span></>}>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th>کالا</th><th className="num">موجودی</th><th className="num">تقاضای پیش‌بینی‌شده</th><th className="num">حد بالای بازه</th><th>روش</th><th>وضعیت</th></tr></thead>
              <tbody>{d.restock.length === 0 && <tr><td colSpan={6} className="muted">داده کافی برای پیش‌بینی تقاضای هیچ کالایی نیست.</td></tr>}{d.restock.map((r) => (
                <tr key={r.product_id}><td>{r.product_name} <bdi dir="ltr" className="muted">{r.sku}</bdi></td><td className="num">{faInt(r.on_hand)}</td>
                  <td className="num">{faDec(r.forecast_units)}</td><td className="num">{faDec(r.forecast_hi)}</td><td>{METHOD_FA[r.method] ?? r.method}</td>
                  <td>{r.signal === 'covered' ? SIGNAL_FA.covered : <strong>{SIGNAL_FA[r.signal]}</strong>}</td></tr>
              ))}</tbody>
            </table></div></div>
            <p className="muted">هشدار داخل اپ است، نه پیام به مشتری. کالایی که داده کافی ندارد اینجا نیست.</p>
          </Details>

          <Details id="rp-h" title="نقطه سفارش هر کالا" extra={<><span className="muted">{d.reorder.length === 0 ? 'هنوز محاسبه نشده' : `${faInt(d.reorder.filter((r) => (r.order_qty ?? 0) > 0).length)} کالا به نقطه سفارش رسیده`}</span></>}>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th>کالا</th><th className="num">موجودی</th><th className="num">نقطه سفارش</th><th className="num">سفارش بدهید</th><th>مناسبت پیش رو</th></tr></thead>
              <tbody>{d.reorder.length === 0 && <tr><td colSpan={5} className="muted">پیش‌بینی هفتگی هنوز نقطه سفارشی نساخته است.</td></tr>}{d.reorder.map((r) => (
                <tr key={r.product_id}><td>{r.product_name} <bdi dir="ltr" className="muted">{r.sku}</bdi></td>
                  <td className="num">{r.on_hand == null ? '—' : faInt(r.on_hand)}</td><td className="num">{faInt(r.reorder_point)}</td>
                  <td className="num">{r.order_qty == null ? '—' : r.order_qty > 0 ? <strong>{faInt(r.order_qty)}</strong> : '۰'}</td>
                  <td>{r.evidence.calendar_effects.length ? r.evidence.calendar_effects.map((e) => `${FLAG_FA[e.flag] ?? e.flag} (${e.effect >= 0 ? '+' : '−'}${faInt(Math.abs(Math.round(e.effect * 100)))}٪)`).join('، ') : '—'}</td></tr>
              ))}</tbody>
            </table></div></div>
            <p className="muted">نقطه سفارش = فروش پیش‌بینی‌شده در {faInt(d.reorder[0]?.lead_days ?? 7)} روز تأمین + ذخیره اطمینان (بازه ۸۰٪ همان روزها). وقتی موجودی به آن برسد، «سفارش بدهید» تا سطح فروش یک هفته بیشتر را می‌گوید. اثر نوروز، فصل گردشگری و روزهای حقوق از فروش خود فروشگاه سنجیده شده و فقط وقتی به کار رفته که پیش‌بینی را دقیق‌تر کرده است.</p>
          </Details>

          <Details id="c-h" title="دسته‌ها: ۴ هفته آینده">
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th>دسته</th><th className="num">درآمد</th><th className="num">تعداد</th><th>روش (درآمد)</th><th className="num">خطای آزمون</th></tr></thead>
              <tbody>{cats.length === 0 && <tr><td colSpan={5} className="muted">برای هیچ دسته‌ای پیش‌بینی ساخته نشده است.</td></tr>}{cats.map((id) => {
                const f = (m: string) => run.forecasts.filter((x) => x.scope === 'category' && x.scope_id === id && x.metric === m);
                const c = chosen('category', 'revenue', id);
                return (
                  <tr key={id}><td>{d.names.categories[id] ?? id}</td><td className="num">{f('revenue').length ? faTomanCompact(sum(f('revenue'))) : '—'}</td>
                    <td className="num">{f('units').length ? faInt(Math.round(sum(f('units')))) : '—'}</td><td>{METHOD_FA[c?.method ?? ''] ?? '—'}</td>
                    <td className="num">{c?.wape == null ? '—' : faPct(c.wape)}</td></tr>
                );
              })}</tbody>
            </table></div></div>
          </Details>

          <Details id="b-h" title="آزمون روش‌ها (کل فروشگاه)">
            <div className="card"><BacktestTable rows={run.backtests.filter((b) => b.scope === 'seller')} label={(b) => METRIC_FA[b.metric]} /></div>
            <p className="muted">هر روش از ۸ هفته اخیر، فقط با داده قبل از آن هفته، ۱ تا ۴ هفته جلوتر را پیش‌بینی کرده است. WAPE = جمع خطای مطلق ÷ جمع فروش واقعی؛ MASE بالاتر از ۱ یعنی بدتر از «همان هفته قبل» در داده آموزش؛ سوگیری منفی یعنی کم‌برآوردی. روشی جای میانگین متحرک را می‌گیرد که بیش از ۲٪ خطای کل کمتری داشته باشد و خطای آن در نیمه اخیر آزمون بیشتر نشود. نسخه <bdi dir="ltr">{run.model_version}</bdi>.</p>
          </Details>
        </>
      )}

      {d.accuracy.length > 0 && (
        <Details id="a-h" title="دقت پیش‌بینی‌های گذشته (ارزیابی زنده)">
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>سری</th><th className="num">افق (۱ = هفته صدور)</th><th className="num">تعداد هفته</th><th className="num">WAPE</th><th className="num">سوگیری</th><th className="num">داخل بازه ۸۰٪</th></tr></thead>
            <tbody>{d.accuracy.filter((a) => a.scope === 'seller').map((a, i) => (
              <tr key={i}><td>{METRIC_FA[a.metric]}</td><td className="num">{faInt(a.horizon_weeks)}</td><td className="num">{faInt(a.weeks)}</td>
                <td className="num">{a.wape == null ? '—' : faPct(a.wape)}</td><td className="num">{a.bias == null ? '—' : faPct(a.bias)}</td><td className="num">{faPct(a.inside_band)}</td></tr>
            ))}</tbody>
          </table></div></div>
        </Details>
      )}

      <Details id="s-h" title="فصلی‌بودن دسته‌ها">
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>دسته</th>{['spring', 'summer', 'autumn', 'winter'].map((s) => <th key={s} className="num">{SEASON_FA[s]}</th>)}<th>فصل اعلام‌شده کالاها</th></tr></thead>
          <tbody>{seasonCats.length === 0 && <tr><td colSpan={6} className="muted">هنوز داده کافی برای فصلی‌بودن دسته‌ها نیست.</td></tr>}{seasonCats.map((id) => {
            const rs = d.seasons.filter((s) => s.category_id === id);
            return (
              <tr key={id}><td>{rs[0]?.category_name}</td>
                {['spring', 'summer', 'autumn', 'winter'].map((s) => {
                  const r = rs.find((x) => x.season === s);
                  return <td key={s} className="num">{!r || r.confidence === 'insufficient' ? '—' : `${faDec(r.season_index)}${r.confidence === 'low' ? '*' : ''}`}</td>;
                })}
                <td>{rs[0]?.declared_season ? SEASON_FA[rs[0].declared_season] ?? rs[0].declared_season : 'ثبت نشده'}</td></tr>
            );
          })}</tbody>
        </table></div></div>
        <p className="muted">شاخص = تعداد فروش روزانه در آن فصل ÷ میانگین کل دسته (۱ یعنی معمولی). * یعنی آن فصل فقط یک بار در تاریخچه دیده شده و شاخص، روند و فصل را از هم جدا نمی‌کند (اطمینان کم). پیش‌بینی فصلی واقعی دست‌کم دو سال داده لازم دارد.</p>
      </Details>

      <Details id="e-h" title="رویدادهای تقویم">
        {d.events.length === 0 ? <p className="notice">رویدادی در تقویم نیست.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>رویداد</th><th>تاریخ</th><th>وضعیت</th><th className="num">اثر بر فروش روزانه</th><th>مبنا</th></tr></thead>
            <tbody>{d.events.map((e) => (
              <tr key={e.event_id}><td>{e.title}</td><td>{faDate(e.event_date)}{e.end_date ? ` تا ${faDate(e.end_date)}` : ''}</td>
                <td>{e.status === 'past' ? 'گذشته' : e.status === 'ongoing' ? 'در جریان' : 'پیش رو'}</td>
                <td className="num">{e.effect == null ? '—' : `\u2066${Number(e.effect) > 0 ? '+' : ''}${faPct(e.effect)}\u2069`}</td>
                <td>{e.status === 'past' ? `${faTomanCompact(e.event_daily_revenue)} در روز در برابر ${faTomanCompact(e.baseline_daily_revenue)} در ۲۸ روز قبل`
                  : e.past_events_of_type > 0 ? `میانگین ${faInt(e.past_events_of_type)} رویداد گذشته از همین نوع` : 'رویداد مشابه گذشته‌ای نیست؛ عددی ادعا نمی‌شود'}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">اثر رویداد در عدد پیش‌بینی وارد نمی‌شود؛ فقط کنار آن نمایش داده می‌شود تا با تکرار رویدادها شواهد کافی جمع شود.</p>
      </Details>
    </main>
  );
}
