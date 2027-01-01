import History from './history';
import { activity, history, outcomes } from '@/modules/competitors/history';
import { coverageIssue, evidence, latestSource, marketTrend } from '@/modules/competitors/response';
import { FilterLink } from '../filter-link';
import { mayPrepare } from '@/modules/team';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { changeSource } from './watch';
import { choices, marketLink, observations, rivalName, relations } from '@/modules/competitors/watch';
import { getGoalPlan } from '@/modules/goals';
import { goalGap } from '@/modules/goals/decision-review';
import { seesOwnerViews, getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDateTime, faDec, faInt, faSigned, faTomanCompact } from '@/lib/format';
import { competitorConnectorAction, competitorConnectorConfigAction } from '../actions';
import { ALERT_FA, AVAILABILITY_FA, getAlerts, getConnectors, getTracked, siteForUrl, RECOMMENDATION_FA } from '@/modules/competitors';
import { Details, Finding, Findings } from '../finding';

// what the owner does with each recommendation, and why (in their words)
const REC_WHY: Record<string, string> = {
  price_review: 'بهای واحد و هزینه‌های جانبی را پیش از هر تصمیم بررسی کنید.',
  bundle: 'هم‌قیمت شدن سود را کم می‌کند، ولی این کالا با کالای دیگری زیاد با هم خریده می‌شود.',
  service_perk: 'هم‌قیمتی سود ناخالص مثبتی ندارد. مزیت خدمات را بررسی کنید.',
};

export const dynamic = 'force-dynamic';

export default async function CompetitorsPage({searchParams}: {searchParams: Promise<{focus?:string;offset?:string; h?:string; margin?:string}>}) {
  const claims = await getSessionClaims('/competitors');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const query = await searchParams;
  const offset=Math.min(1000000,Math.max(0,Math.floor((Number(query.offset)||0)/10)*10));
  const horizon = Number(query.h);
  const minMargin = Math.max(0,Math.min(100,Number(query.margin)||0));
  const owner = claims.seller_role === 'owner';
  const save = changeSource.bind(null, claims.seller_id);
  const d = await withTenant(claims, async (db) => {
    const prep = await mayPrepare(db, claims.seller_role);
    const ready = prep && (await db.query("SELECT to_regclass('public.market_events') IS NOT NULL ok")).rows[0].ok;
    const sources = ready ? (await db.query(`SELECT q.*,exists(select from public.competitor_tracking t where t.seller_id=q.seller_id and t.source_url=q.url and t.status='active' and t.product_id is not null) linked, exists(
      select from public.competitor_tracking t join public.products p on p.seller_id=t.seller_id and p.id=t.product_id
      join public.competitor_price_observations o on o.seller_id=t.seller_id and o.tracking_id=t.id and o.observed_at=t.checked_at
      where t.seller_id=q.seller_id and t.source_url=q.url and t.status='active' and t.error_count=0 and app.market_allowed(t.id)
        and t.checked_at between now()-interval '7 days' and now() and t.availability='in_stock'
        and o.origin like 'adapter:%' and o.price=t.current_price and o.price>0 and p.is_active and p.sale_price>0
    ) auto_price, (SELECT industry_key FROM public.business_profiles LIMIT 1) industry FROM (${latestSource}) q ORDER BY added_at DESC`)).rows : [];
    const focus=sources.find(s=>s.id===query.focus);
    const events=focus ? await history(db,focus.id,focus.url,offset) : [];
    const impact=ready && sources.length ? (await db.query(`select count(distinct body->'market'->>'id') used,count(*) plans,count(*) filter(where state in ('ready','done')) accepted,
      count(*) filter(where state='done' and body->'result' is not null) results
      from public.coach_reviews where seller_id=app.current_seller_id() and kind='plan' and body->'market'->>'id'=any($1::text[])
      and modified between now()-interval '7 days' and now()`,[sources.map(s=>s.id)])).rows[0]:null;
    return {prep, ready, sources,events,impact,
    results:focus ? await outcomes(db,focus.id) : [],
    counts:focus?.kind==='web' ? await activity(db,focus.id,asOf) : null,
    goal: seesOwnerViews(claims) && [3,6,12].includes(horizon) ? (await getGoalPlan(db,asOf,[horizon]))[0] : null,
    tracked: await getTracked(db), alerts: await getAlerts(db, asOf), connectors: await getConnectors(db),
    products: focus && (focus.kind==='web'||events.some(e=>e.item)) ? (await db.query('SELECT id, sku, name FROM public.products WHERE is_active ORDER BY sku')).rows : [],
  }; });
  const profiles=new Map<string,typeof d.sources>();
  for(const s of d.sources){
    const name=rivalName(s);
    if(!profiles.has(name))profiles.set(name,[]);
    profiles.get(name)!.push(s);
  }
  const recent=d.sources.filter(s=>{
          const at=[s.latest_at,s.post_at,s.observed_at,...d.tracked.filter(t=>t.source_url===s.url && t.status==='active' && !t.error_count).map(t=>t.checked_at)];
          return at.some(x=>x && +new Date(x)<=Date.now() && +new Date(x)>=Date.now()-7*86400000);
  });
  const gap = d.goal ? goalGap(d.goal).gap : 0;
  const active = d.alerts.filter((a) => a.alert !== 'none');
  const decisive = active.filter(a=>a.alert!=='stale' && a.availability==='in_stock' &&
    Number(a.cost_price)>0 && REC_WHY[a.recommendation]);
  const sites = d.connectors.filter((c) => c.adapter === 'web_page');
  const crawler = process.env.COMPETITOR_CRAWLER_ENABLED === 'true';

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>دیده‌بان رقبا</h1>
          <div className="muted">قیمت فروش شما خودکار تغییر نمی‌کند.</div>
        </div>
        <div className="topbar-actions"><Link href="/basket" className="btn">سبد و بسته</Link></div>
      </header>

      {d.prep && !d.ready && <p className="notice">ثبت لینک به به‌روزرسانی پایگاه داده نیاز دارد.</p>}
      {d.ready && <section id="sources" className="card card-body" style={{display:'grid',gap:12,minWidth:0}}>
        <form action={save.bind(null,'add')} className="inline-form">
          <textarea name="address" aria-label="لینک رقیب" dir="ltr" placeholder="لینک‌های یک رقیب، هر کدام در یک خط" rows={2} required maxLength={10010} style={{minWidth:0,flex:'1 1 240px'}}/>
          <input name="rival" list="rivals" aria-label="نام رقیب" placeholder="نام رقیب یا انتخاب از سابقه" maxLength={80}/>
          <datalist id="rivals">{[...profiles.keys()].map(name=><option key={name} value={name}/>)}</datalist>
          <button className="btn btn-primary" type="submit" value="add">ثبت لینک</button>
        </form>
        {!!d.sources.length && <details><summary>کیفیت رصد ۷ روز اخیر · {faInt(d.sources.filter(s=>s.auto_price).length)} نشانی با قیمت خودکار قابل مقایسه از {faInt(d.sources.length)}</summary>
          {(['web','instagram','telegram'] as const).map(kind=>{
            const links=d.sources.filter(s=>s.kind===kind);
            const seen=recent.filter(s=>s.kind===kind).length;
            return links.length?<p key={kind}>{{web:'سایت',instagram:'اینستاگرام',telegram:'تلگرام'}[kind]} · {faInt(links.length)} نشانی، {faInt(links.length-seen)} بدون شاهد تازه، {faInt(seen)} بررسی یا مشاهده، {faInt(links.filter(s=>s.linked).length)} متصل به کالا، {faInt(links.filter(s=>s.auto_price).length)} دارای قیمت قابل مقایسه</p>:null;
          })}
          <small>هر نشانی یک بار شمارش می‌شود. فقط قیمت خودکار تازه برای کالای موجود با مشخصات تأییدشده و قیمت فروشگاه محاسبه می‌شود. متن و عکس نیازمند تطبیق‌اند.</small>
          {d.impact&&<p>نشانی‌های دارای برنامه در ۷ روز اخیر · {faInt(+d.impact.used)}، شامل برنامه‌های تازه یا به‌روزشده · {faInt(+d.impact.plans)} برنامه، {faInt(+d.impact.accepted)} آماده یا اجراشده، {faInt(+d.impact.results)} نتیجه ثبت‌شده</p>}
        </details>}
        {!d.sources.length && <small>نشانی سایت، پیج یا کانال کافی است. لینک به‌تنهایی مجوز دریافت خودکار نیست.</small>}
        {[...profiles].map(([name,list])=><details key={name} open={list.some(s=>s.id===query.focus)} style={{minWidth:0,overflowWrap:'anywhere'}}>
          <summary><strong>{name}</strong> · {faInt(list.length)} منبع {relations[list[0].relation]} {list[0].area}</summary>
          {list.map(s=>{
          const link = marketLink(s.url);
          if (!link || link.kind!==s.kind) return null;
          const web = s.kind==='web', tg = s.kind==='telegram';
          const source = siteForUrl(sites,s.url);
          const t = web && d.tracked.find(x=>x.source_url===s.url && sites.some(c=>c.source===x.source));
          const status = !web ? (s.latest_at ? 'شاهد دریافتی · '+faDateTime(s.latest_at) : tg && s.post_id ? 'آخرین پست دریافتی' : s.observed_at?'مشاهده ثبت شده':'فقط لینک') :
            !t ? 'بدون اتصال به کالا' : t.status==='error' ? 'خطا در دریافت' : t.status!=='active'||!source||!crawler ? 'بررسی خاموش' :
            t.error_count ? 'خطا در دریافت' : !t.checked_at ? 'در انتظار بررسی' : 'بررسی در '+faDateTime(t.checked_at);
          const paired=t&&t.id===s.matched_id&&s.matched_name===t.product_name&&s.matched_sku===t.sku&&s.matched_at&&Date.now()-Number(new Date(s.matched_at))<=30*86400000;
          const matchLabel=s.industry==='beauty'?'برند، نوع محصول، غلظت یا فرمول، اصالت و حجم یکسان است.':s.industry==='fashion'?'مدل، جنس و سایز یکسان است.':s.industry==='cafe'?'ترکیب، اندازه سرو و اقلام همراه یکسان است.':'مدل، مشخصات، تعداد و واحد کالا یکسان است.';
          const signal = evidence(s,t && source && t.status==='active' && !t.error_count ?
            d.alerts.find(a=>a.tracking_id===t.id) : undefined);
          const focus = query.focus===s.id;
          const trend=focus ? marketTrend(d.counts,signal?.kind) : '';
          if(!focus) return <div key={s.id} style={{marginBlock:10}}>
            <FilterLink href={'/competitors?focus='+s.id+'#sources'}>
              {web?'سایت':tg?'تلگرام':'اینستاگرام'} · <bdi>{t?.product_name||link.label}</bdi> · {status}
              {s.catalog && ' · جست‌وجوی کالا'} {signal && (signal.kind==='verify'?' · نیازمند تطبیق':' · بررسی پیشنهاد')} {signal && (signal.kind==='price'?t?.checked_at:(s.latest_at??s.observed_at??s.post_at)) && faDateTime(signal.kind==='price'?t.checked_at:s.latest_at??s.observed_at??s.post_at)}
            </FilterLink>
          </div>;
          return <details key={s.id} open={focus} style={{overflowWrap:'anywhere',minWidth:0}}>
            <summary><b>{web?'سایت':tg?'تلگرام':'اینستاگرام'} · <bdi dir="ltr">{link.label}</bdi></b>
              {t && ' · '+t.product_name} · {status}
              {s.observation && ' · '+observations[s.observation]}</summary>
            <div style={{display:'grid',gap:10,paddingBlock:10,minWidth:0}}>
              <a href={link.url} target="_blank" rel="noopener noreferrer nofollow"><bdi dir="ltr">{link.url}</bdi> ↗</a>
              <details><summary>تنظیم پرونده و جابه‌جایی منبع</summary>
                <form action={save.bind(null,'profile')} className="inline-form">
                  <input type="hidden" name="id" value={s.id}/>
                  <input required name="rival" list="rivals" maxLength={80} defaultValue={name} aria-label="پرونده رقیب"/>
                  <input name="area" maxLength={80} placeholder="محدوده اختیاری" defaultValue={s.area||''}/>
                  <select name="relation" defaultValue={s.relation||''} aria-label="نوع رقیب">
                    <option value="">نامشخص</option>
                    {Object.entries(relations).map(([k,v])=><option key={k} value={k}>{v}</option>)}
                  </select><button className="btn">ذخیره در این پرونده</button>
                </form></details>
              {web && !t && <details open={s.catalog||new URL(link.url).pathname==='/'}>
                <summary>یافتن کالاها از این صفحه</summary>
                {s.catalog && <p>{!crawler||!source||process.env.KIMIA_MARKET_DISCOVERY!=='true'?'بررسی سایت خاموش است':s.scan_status==='found'?'کالا پیدا شد':s.scan_status==='empty'?'کالای قابل تشخیص پیدا نشد':s.scan_status==='error'?'دریافت ناموفق':s.scan_status==='checking'?'در حال بررسی':'در انتظار پردازشگر'} {s.scanned_at && faDateTime(s.scanned_at)}</p>}
                <form action={save.bind(null,s.catalog?'stop':'scan')} className="inline-form">
                  <input type="hidden" name="id" value={s.id}/>
                  {!s.catalog && !source && <input required name="permission" minLength={20} placeholder="مبنای مجوز خواندن روزانه سایت" aria-label="مجوز کشف کالا"/>}
                  <button className="btn">{s.catalog?'توقف کشف کالا':'بررسی روزانه صفحه مجاز'}</button>
                </form>
                <small>فقط لینک‌های محصول همین دامنه بررسی می‌شوند. پردازشگر کشف کالا باید روی سرور فعال باشد.</small>
              </details>}
              {tg && !s.post_id && <small>اگر فرستنده مجاز هستید، پست عمومی را برای ربات کیمیا فوروارد کنید.</small>}
              {tg && (s.post_id ? <div><a href={link.url+'/'+s.post_id} target="_blank" rel="noopener noreferrer">مشاهده پست</a> · {faDateTime(s.post_at)} ·
                {s.price_toman ? ' مبلغ متن '+faInt(Number(s.price_toman))+' تومان، خارج از مقایسه کالا' : ' مبلغ قطعی پیدا نشد'}</div>
                : <small>دریافت مستقیم پست‌های جدید نیاز به عضویت مجاز ربات دارد.</small>)}
              {web && t && <small>۱۴ روز کامل اخیر · پیگیری باز {faInt(d.counts?.[0]?.pending??0)} · بسته‌شده بدون خرید {faInt(d.counts?.[0]?.missed??0)} · {coverageIssue(d.counts)}</small>}
              {trend && <div className="notice">{trend}</div>}
              {(signal||trend) && <Link className="btn" prefetch={false}
                href={'/decisions?store='+claims.seller_id+'&market='+s.id+'#market-plan'}>
                {signal?.kind==='verify'||(signal?.kind==='price'&&coverageIssue(d.counts))?'بررسی تطابق با مربی':'پیشنهاد کیمیاگر برای این رقیب'}</Link>}
              {!signal && !trend && s.observation && <small>برای پیشنهاد تازه، مشاهده را دوباره بررسی و ثبت کنید.</small>}
              <History id={s.id} offset={offset} industry={s.industry} rows={d.events} results={d.results}
                counts={d.counts} products={d.products} candidate={save.bind(null,'candidate')}/>
              {process.env.KIMIA_MARKET_OCR==='true' && <details><summary>خواندن عکس محصول یا آگهی</summary>
                <form action={save.bind(null,'image')} style={{display:'grid',gap:8,minWidth:0}}>
                  <input type="hidden" name="id" value={s.id}/>
                  <input type="file" accept="image/png,image/jpeg" name="photo" required style={{maxWidth:'100%',minWidth:0}}/>
                  <small>تا ۴ مگابایت، بدون اطلاعات شخصی. خود عکس ذخیره نمی‌شود.</small>
                  <button className="btn">استخراج اطلاعات</button>
                </form></details>}
              {web&&t&&t.status==='active'&&(paired?<p>تطابق مشخصات در {faDateTime(s.matched_at)} تأیید شده است.</p>:<form action={save.bind(null,'verify')}>
                <input type="hidden" name="id" value={s.id}/><input type="hidden" name="track" value={t.id}/>
                <p>تا تأیید تطابق با {t.product_name}، قیمت این صفحه وارد پیشنهاد نمی‌شود.</p><label><input type="checkbox" required name="same" value="yes"/>{matchLabel}</label>
                <button className="btn">تأیید تطابق برای ۳۰ روز</button></form>)}
              {web && !t && !s.catalog && (
                !d.products.length ? <p>ابتدا کالا را در فروشگاه ثبت کنید.</p> :
                <form action={save.bind(null,'pair')} style={{display:'grid',gap:8,minWidth:0}}>
                  <input type="hidden" name="id" value={s.id}/>
                  <label><input type="checkbox" name="same" value="yes" required/>{matchLabel} اعتبار بررسی ۳۰ روز است.</label>
                  <select name="product" aria-label="کالای یکسان" defaultValue="" required style={{width:'100%',minWidth:0}}>
                    <option value="" disabled>انتخاب کالای فروشگاه</option>
                    {d.products.map(p=><option key={p.id} value={p.id}>{p.name} · {p.sku}</option>)}
                  </select>
                  {!source && <input required name="permission" minLength={20} placeholder="مبنای مجوز خواندن روزانه سایت" aria-label="مبنای مجوز" />}
                  <small>فقط یک قیمت ساختاریافته با واحد مشخص پذیرفته می‌شود. {crawler?'':'دریافت خودکار روی سرور خاموش است.'}</small>
                  <button className="btn" type="submit" value="pair">اتصال کالا</button>
                </form>)}
              {s.observation && <small>آخرین مشاهده فروشگاه · {observations[s.observation]} · {faDateTime(s.observed_at)}</small>}
              <form action={save.bind(null,'observe')} className="inline-form">
                <input type="hidden" name="id" value={s.id}/>
                <select name="note" aria-label="مشاهده" defaultValue="" required>
                  <option value="" disabled>چه دیدید؟</option>
                  {choices(s.industry).map(k=><option key={k} value={k}>{observations[k]}</option>)}
                </select>
                <button className="btn" type="submit" value="observe">ثبت مشاهده</button>
              </form>
              {owner && <details><summary>حذف منبع</summary><form action={save.bind(null,'remove')}>
                <input type="hidden" name="id" value={s.id}/>
                <button className="btn" type="submit" value="remove">حذف لینک و سوابق دیده‌بان و توقف ردیابی همین نشانی</button></form></details>}
            </div>
          </details>
        })}</details>)}
      </section>}

      {decisive.length>0 && <Findings id="find-h" empty="">
        {decisive.slice(0, 5).map((a) => (
          <Finding key={a.tracking_id} tone={a.recommendation === 'service_perk' ? 'bad' : 'warn'} title={`${a.product_name}: ${ALERT_FA[a.alert]}`}
            data={`قیمت شما ${faTomanCompact(a.our_price)} · ${a.competitor_name} ${faTomanCompact(a.competitor_price)}${a.gap_pct == null ? '' : ` (${faDec(a.gap_pct)}٪ فاصله)`} · ${faDateTime(a.checked_at)}`}
            analysis={REC_WHY[a.recommendation]} action={RECOMMENDATION_FA[a.recommendation]}
            value={a.margin_if_matched == null ? undefined : `سود هر عدد اگر هم‌قیمت شوید: ${faTomanCompact(a.margin_if_matched)}`} />
        ))}
      </Findings>}

      {gap>0 && <section className="card card-body"><h2>اثر قیمت بر پوشش کسری درآمد</h2>
        <p>کسری مبنای تصمیم {faTomanCompact(gap)} است. تعداد زیر فرض می‌کند کل کسری از فروش یک کالا پوشش داده شود. تقاضا و موجودی لازم باید جداگانه بررسی شوند.</p>
        <ul>{active.filter(a=>a.alert==='competitor_lower' && a.our_price>0 && a.competitor_price>0).map(a=>
          <li key={a.tracking_id}>{a.product_name} · با قیمت فعلی {faInt(Math.ceil(gap/Number(a.our_price)))} واحد.
            {Number(a.cost_price)>0 && Number(a.margin_if_matched)>0 && 100*Number(a.margin_if_matched)>=minMargin*Number(a.competitor_price)
              ? ' با قیمت '+a.competitor_name+'، '+faInt(Math.ceil(gap/Number(a.competitor_price)))+' واحد لازم است.'
              : ' بهای خرید یا حاشیه سود، هم‌قیمت شدن با رقیب را توجیه نمی‌کند.'}</li>)}</ul>
        {!active.some(a=>a.alert==='competitor_lower' && a.our_price>0 && a.competitor_price>0) && <p>برای مقایسه، قیمت پایین‌تر و به‌روز رقیب لازم است.</p>}
      </section>}
      {d.alerts.length>0 && <Details id="al-h" title="هشدارها" extra={<><span className="muted">{active.length ? `${faInt(active.length)} مورد` : 'هشداری نیست'}</span></>}>
        {d.alerts.length === 0 ? <p className="notice">هنوز قیمت رقیبی ثبت نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کالا</th><th>رقیب</th><th className="num">قیمت ما</th><th className="num">قیمت رقیب</th><th className="num">فاصله</th>
              <th className="num">حاشیه اگر هم‌قیمت شویم</th><th>هشدار</th><th>پیشنهاد</th></tr></thead>
            <tbody>{d.alerts.map((a) => (
              <tr key={a.tracking_id}><td>{a.product_name} <bdi dir="ltr" className="muted">{a.sku}</bdi></td><td>{a.competitor_name}</td>
                <td className="num">{faTomanCompact(a.our_price)}</td>
                <td className="num">{faTomanCompact(a.competitor_price)}{a.change_pct != null && Number(a.change_pct) !== 0 ? <span className="muted"> ({faSigned(a.change_pct, '٪')})</span> : null}</td>
                <td className="num">{a.gap_pct == null ? '—' : `${faDec(a.gap_pct)}٪`}</td>
                <td className="num">{faTomanCompact(a.margin_if_matched)}</td>
                <td>{a.alert === 'none' ? '—' : <strong>{ALERT_FA[a.alert]}</strong>}{a.availability === 'out_of_stock' ? ' · رقیب ناموجود' : ''}</td>
                <td>{RECOMMENDATION_FA[a.recommendation] ?? a.recommendation}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">فاصله = (قیمت ما − قیمت رقیب) ÷ قیمت ما. اگر هم‌قیمت شدن سود هر واحد را صفر یا منفی کند، پیشنهاد مزیت خدماتی است نه تخفیف؛ اگر کالا بسته معنادار دارد، بسته. هر تغییر قیمت تصمیم مالک است.</p>
      </Details>}

      {sites.length>0 && <Details id="site-h" title="وضعیت سایت‌ها" extra={<span>{!crawler && 'بررسی خودکار خاموش است'}</span>}>
          {sites.length > 0 && (
            <ul className="today-list">{sites.map((c) => (
              <li key={c.source}><b>{c.config?.note ?? c.config?.host}</b> · <bdi dir="ltr">{c.config?.host}</bdi> · {c.enabled ? 'روشن' : 'خاموش'}
                {c.last_success_at && <> · آخرین موفقیت {faDateTime(c.last_success_at)}</>}
                {c.last_error && <div className="muted">آخرین خطا: {c.last_error}</div>}</li>
            ))}</ul>
          )}
      </Details>}

      {d.tracked.length>0 && <Details id="tr-h" title="کالاهای ردیابی‌شده">
        {d.tracked.length > 0 && (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کالا</th><th>رقیب</th><th>منبع</th><th className="num">قیمت فعلی</th><th>وضعیت کالا نزد رقیب</th><th>آخرین بررسی</th></tr></thead>
            <tbody>{d.tracked.map((t) => (
              <tr key={t.id}><td>{t.product_name}</td><td>{t.competitor_name}{t.source_url ? <> · <a href={t.source_url} target="_blank" rel="noopener noreferrer nofollow">لینک</a></> : null}</td>
                <td>{t.source === 'manual' ? 'دستی' : sites.find((x) => x.source === t.source) ? `خودکار از ${sites.find((x) => x.source === t.source)?.config.host}` : t.source}{t.error_count > 0 && <div className="muted">{faInt(t.error_count)} خطا</div>}</td><td className="num">{t.current_price ? faTomanCompact(t.current_price) : '—'}</td>
                <td>{AVAILABILITY_FA[t.availability]}</td><td>{t.checked_at ? faDateTime(t.checked_at) : '—'}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
      </Details>}

      {/* automatic checks need a competitor with an official JSON API, which shops selling on Instagram rarely have:
          folded away unless a connection is on (the kill switch then stays in sight) */}
      <details className="advanced" open={d.connectors.some((c) => c.enabled && c.adapter !== 'web_page') || undefined}>
        <summary><h2 id="conn-h">پیشرفته: اتصال خودکار به API رقبا</h2></summary>
        <div className="section-head">
          <span className="muted">فقط اگر رقیبی API رسمی دارد.</span>
          <form action={competitorConnectorAction}><input type="hidden" name="op" value="kill" /><button type="submit" className="btn">توقف بررسی سایت‌ها و APIها</button></form></div>
        <p className="notice">اتصال خودکار فقط با API رسمی یا منبع مجاز و پس از بررسی قانونی: رعایت قوانین استفاده و محدودیت درخواست، بدون دور زدن احراز هویت. وقتی API گرفتید: (۱) کلید را در محیط Worker با نامی مثل <bdi dir="ltr">COMPETITOR_SHOP_KEY</bdi> بگذارید (هرگز اینجا) و از اپراتور پلتفرم بخواهید آن را به فروشگاه شما و میزبان API متصل کند، (۲) تنظیمات را ثبت کنید، (۳) با <bdi dir="ltr">npm run competitor:test-connector</bdi> آزمایش کنید، (۴) با تأییدیه قانونی روشن کنید.</p>
        {d.connectors.some((c) => c.adapter !== 'web_page') && (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>منبع</th><th>وضعیت</th><th>آداپتور و نشانی</th><th>تأییدیه قانونی</th><th className="num">در صف</th><th>سلامت</th></tr></thead>
            <tbody>{d.connectors.filter((c) => c.adapter !== 'web_page').map((c) => (
              <tr key={c.source}><td><bdi dir="ltr">{c.source}</bdi></td><td>{c.enabled ? 'روشن' : 'خاموش'}</td>
                <td className="wrap">{c.adapter === 'fixture' ? 'آزمایشی (فایل محلی)' : c.config?.url_template ? <><bdi dir="ltr">{c.config.url_template}</bdi> · هر {faInt(c.refresh_hours)} ساعت</> : 'تنظیم نشده'}</td>
                <td className="wrap">{c.legal_attestation ? `${c.legal_attestation} (${faDateTime(c.legal_attested_at)})` : '—'}</td>
                <td className="num">{faInt(c.queued)}</td>
                <td>{c.circuit_open_until && new Date(c.circuit_open_until) > new Date() ? `قطع موقت تا ${faDateTime(c.circuit_open_until)}`
                  : c.consecutive_failures ? `${faInt(c.consecutive_failures)} خطای پیاپی` : c.last_success_at ? `آخرین موفقیت ${faDateTime(c.last_success_at)}` : '—'}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        {owner && (
          <div className="card" style={{ marginBlockStart: 12 }}><div className="card-body">
            <form action={competitorConnectorConfigAction} style={{ display: 'grid', gap: 8 }}>
              <div className="inline-form">
                <input name="source" placeholder="نام منبع (لاتین)" aria-label="نام منبع" dir="ltr" required />
                <select name="adapter" aria-label="آداپتور" defaultValue="http_json"><option value="http_json">API رسمی (JSON)</option><option value="fixture">آزمایشی (فایل محلی)</option></select>
                <input name="refreshHours" inputMode="numeric" defaultValue="24" aria-label="فاصله بررسی (ساعت)" />
              </div>
              <textarea name="config" dir="ltr" rows={6} aria-label="تنظیمات JSON"
                defaultValue={JSON.stringify({ url_template: 'https://api.example.ir/v1/products/{identifier}/price', auth: { type: 'header', name: 'X-Api-Key', secret_env: 'COMPETITOR_SHOP_KEY' }, price_path: 'data.price', availability_path: 'data.stock', currency: 'IRT' }, null, 2)} />
              <div><button type="submit" className="btn">ثبت تنظیمات (اتصال خاموش می‌شود تا دوباره تأیید کنید)</button></div>
            </form>
            <form action={competitorConnectorAction} className="inline-form" style={{ marginBlockStart: 12 }}>
              <input name="source" placeholder="نام منبع (لاتین)" aria-label="نام منبع" dir="ltr" required />
              <input name="attestation" placeholder="تأییدیه قانونی: کدام API یا قانون استفاده بررسی شد، محدودیت درخواست" aria-label="تأییدیه قانونی" />
              <button type="submit" name="op" value="enable" className="btn">روشن کردن</button>
              <button type="submit" name="op" value="disable" className="btn">خاموش کردن</button>
            </form>
          </div></div>
        )}
      </details>
    </main>
  );
}
