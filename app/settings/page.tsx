import {model,acquisitionFirst} from '@/modules/acquisition/adaptive';
import {analyticsAsOf} from '@/lib/as-of';
import { saveLoyaltyRules } from './loyalty-action';
import { mayPrepare } from '@/modules/team';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt, faTomanCompact } from '@/lib/format';
import { shopWebhookSecret } from '@/lib/shop-webhook.mjs';
import { optOutKeyword } from '@/lib/sms.mjs';
import { baleEnabled, baleInviteLink } from '@/lib/bale.mjs';
import { industryOptions, kitOf } from '@/lib/industry-kits.mjs';
import { MESSAGE_KINDS } from '@/lib/message-kinds.mjs';
import { listMessageTemplates, type MessageTemplate } from '@/modules/messages';
import { PERSONAL_DEFAULT } from '@/modules/calls';
import { CHANNELS, CUSTOMER_TYPES, CYCLES, DEFAULT_CYCLE, foldedPages, INDUSTRIES, SETTING_LABELS } from '@/lib/business-profile.mjs';
import { calibrationText, getActualAov, getBaleLinked, getBirthdayCoverage, getClickStats, getInflationAdjust, getSmsReachability, getBudgetStatus, getBusinessProfile, getCostSettings, getMarketingSettings, getPresetComparison, listCalibrations, listShopIntegrations, type ShopIntegration } from '@/modules/settings';
import { balePreferredAction, birthdayAction, messageTemplateAction, budgetAction, businessProfileAction, clickUrlAction, feedbackSettingsAction, inflationAdjustAction, costSettingsAction, decideCalibrationAction, createShopAction, deliverySettingsAction, ownerNotifyAction, saleReminderAction, shopIntegrationAction } from '../actions';

export const dynamic = 'force-dynamic';

const time = (t: string) => t.slice(0, 5).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);

/** Marketing settings: how and when messages go out. Every change is audited. */
const COST_ERR: Record<string, string> = {
  ship: 'هزینه ارسال باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  fee: 'کارمزد درگاه باید درصدی از ۰ تا ۲۰ باشد؛ برای «وارد نشده» خالی بگذارید.',
  cod: 'کارمزد پرداخت در محل باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  ret: 'هزینه مرجوعی باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  hold: 'هزینه نگهداری موجودی باید درصدی از ۰ تا ۲۰ در ماه باشد؛ برای «وارد نشده» خالی بگذارید.',
};

const MESSAGE_ORDER = Object.keys(MESSAGE_KINDS);

export default async function SettingsPage({ searchParams }: { searchParams: Promise<{ cost_err?: string; msg?: string }> }) {
  const claims = await getSessionClaims('/settings');
  const sp = await searchParams;
  const costErr = COST_ERR[sp.cost_err ?? ''] ?? null;
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  // 0186: the business profile, message wording and unreachable numbers: the owner or a supporter the owner allowed
  const prep = await withTenant(claims, (db) => mayPrepare(db, claims.seller_role));
  const { branchCount,s, b, shops, cost, profile, aov, compare, calib, clicks, infl, reach, bale, bday, messages, store, rules, adaptive } = await withTenant(claims, async (db) => {
    const profile = await getBusinessProfile(db);
    return {
      branchCount:owner?(await db.query("select jsonb_array_length((public.pos_overview()::jsonb)->'branches') n")).rows[0].n:0,
      adaptive:owner?await model(db,analyticsAsOf()):null,rules: (await db.query(`SELECT lp.toman_per_point, lp.point_value_toman, lp.min_redeem_points,
          to_jsonb(lp)->>'max_points_per_invoice' AS max_points_per_invoice,
          to_jsonb(lp)->>'max_discount_per_invoice' AS max_discount_per_invoice,
          (SELECT count(*) = 2 FROM pg_catalog.pg_attribute
            WHERE attrelid = 'public.loyalty_programs'::regclass AND NOT attisdropped
              AND attname IN ('max_points_per_invoice', 'max_discount_per_invoice')) AS ready
        FROM (VALUES (1)) AS base(n) LEFT JOIN public.loyalty_programs lp ON true LIMIT 1`)).rows[0],
      s: await getMarketingSettings(db), b: await getBudgetStatus(db), cost: await getCostSettings(db), shops: owner ? await listShopIntegrations(db) : [] as ShopIntegration[],
      profile, aov: await getActualAov(db), compare: profile ? await getPresetComparison(db, profile) : [], calib: await listCalibrations(db), clicks: await getClickStats(db), infl: await getInflationAdjust(db), reach: await getSmsReachability(db), bale: await getBaleLinked(db), bday: await getBirthdayCoverage(db),
      messages: await listMessageTemplates(db), store: (await db.query('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name as string,
    };
  });
  const pending = compare.filter((c) => c.current !== c.preset);
  const master = process.env.SHOP_WEBHOOK_MASTER_KEY;
  const webhooksOn = process.env.SHOP_WEBHOOKS_ENABLED === 'true' && !!master && master.length >= 32;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  // 0136: the owner's own Bale link for the digest and the morning brief (only when the store's bot is on)
  const baleOwnerLink = s && baleEnabled() ? baleInviteLink(s.owner_bale_code) : null;

  return (
    <main className="shell">

      <header className="topbar">
        <div>
          <h1>تنظیمات</h1>
          {owner&&<Link className="btn" href="/settings/branches">{branchCount>1?'مدیریت شعبه‌ها و صندوق‌ها':'راه‌اندازی صندوق و محل فروش'}</Link>}
          {owner&&<a className="btn" href="/decisions#profile">شناسنامه کسب‌وکار و محدودیت پیشنهادها</a>}
          <div className="muted">تنظیمات اصلی اینجاست؛ بقیه در گروه‌های پایین صفحه · هر تغییر در سابقه ممیزی ثبت می‌شود</div>
        </div>
        <div className="topbar-actions">{owner && <Link href="/team" className="btn">تیم</Link>}{owner && <Link href="/billing" className="btn">اشتراک</Link>}<Link href="/uplift" className="btn">اثر کمپین‌ها</Link></div>
      </header>

      <details className="settings-group" open={sp.msg==="loyalty-saved"||undefined}><summary><strong>امتیاز و تخفیف</strong></summary><section className="section" id="loyalty-rules" aria-labelledby="loyalty-title">
        {adaptive&&<p>{acquisitionFirst(adaptive)?'پاداش را به معرفی منجر به خرید معتبر وصل کن و سقف هزینه را پیش از فعال‌سازی بررسی کن.':'پاداش بازگشت را با فاصله خرید و حاشیه سود مقایسه کن.'} <Link href="/acquisition/hub#invite">بررسی تنظیمات و ارزش معرف‌ها</Link></p>}
        <div className="section-head"><h2 id="loyalty-title">قوانین امتیاز و تخفیف</h2></div>
        <form className="card card-body" action={saveLoyaltyRules}>
          {!rules.ready && <p className="notice" role="status">ویرایش قوانین باشگاه پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>}
          <fieldset className="loyalty-fields" disabled={!owner || !rules.ready} style={{ display: 'grid', gap: 10, border: 0 }}>
            <label>مبلغ خرید برای کسب یک امتیاز پایه (تومان) <input className="input" required inputMode="decimal" name="earn" defaultValue={rules?.toman_per_point ?? 10000} /></label>
            <label>ارزش هر امتیاز هنگام تبدیل به اعتبار خرید (تومان) <input className="input" required inputMode="decimal" name="value" defaultValue={rules?.point_value_toman ?? 100} /></label>
            <label>حداقل امتیاز لازم برای تبدیل <input className="input" required inputMode="numeric" name="minimum" defaultValue={rules?.min_redeem_points ?? 100} /></label>
            <label>سقف امتیاز هر فاکتور پس از اعمال ضریب رده <input className="input" inputMode="numeric" name="pointsCap" placeholder="بدون سقف" defaultValue={rules?.max_points_per_invoice ?? ''} /></label>
            <label>سقف مجموع تخفیف و مصرف کیف پول در هر فاکتور (تومان) <input className="input" inputMode="decimal" name="discountCap" placeholder="بدون سقف" defaultValue={rules?.max_discount_per_invoice ?? ''} /></label>
            <span className="muted">با نرخ فعلی، {faInt(rules?.min_redeem_points ?? 100)} امتیاز برابر با {faDec(Number(rules?.point_value_toman ?? 100) * Number(rules?.min_redeem_points ?? 100))} تومان اعتبار خرید است. برای برداشتن سقف، کادر آن را خالی بگذارید.</span>
            {owner && rules.ready && <button className="btn btn-primary" type="submit">ذخیره قوانین باشگاه</button>}
          </fieldset>
          {sp.msg === 'loyalty-saved' && <p role="status">قوانین باشگاه ذخیره شد.</p>}
          {sp.msg === 'loyalty-invalid' && <p role="alert">نرخ‌ها و تعداد امتیاز باید مثبت باشند. سقف تخفیف می‌تواند صفر باشد. مبلغ را با حداکثر دو رقم اعشار و تعداد امتیاز را صحیح وارد کنید.</p>}
        </form>
      </section></details>

      <details className="settings-group"><summary><strong>نوع کسب‌وکار</strong></summary><section className="section" aria-labelledby="profile-h">
        <div className="section-head"><h2 id="profile-h">نوع کسب‌وکار</h2>
          <span className="muted">{profile ? `${kitOf(profile.industry_key)?.icon ?? ''} ${INDUSTRIES[profile.industry_key]}` : 'هنوز مشخص نشده'}</span></div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <p className="muted" style={{ margin: 0 }}>
            با این چند پاسخ، مرزهای تحلیل (مثلاً بعد از چند روز بی‌خریدی مشتری «رفته» است یا کالا «راکد»)، منو و لحن پیام‌ها
            متناسب با فروشگاه شما می‌شود. این مقادیر شروع کار است؛ وقتی داده کافی جمع شد، سامانه از روی فروش خود شما مقدار دقیق‌تر پیشنهاد می‌دهد
            (<a href="#calib-h">پیشنهادهای تنظیم خودکار</a>) و تصمیم با شماست.
          </p>
          <form action={businessProfileAction} style={{ display: 'grid', gap: 12, maxInlineSize: 560 }}>
            <label style={{ display: 'grid', gap: 4 }}>چه می‌فروشید؟
              <select name="industry" defaultValue={profile?.industry_key ?? ''} required disabled={!prep}>
                <option value="" disabled>انتخاب کنید</option>
                {industryOptions().map((g) => (
                  <optgroup key={g.group} label={g.group}>
                    {g.options.map((o) => <option key={o.value} value={o.value}>{o.icon} {o.label} ({o.hint})</option>)}
                  </optgroup>
                ))}
              </select>
            </label>
            <fieldset style={{ display: 'grid', gap: 4, border: 0, padding: 0, margin: 0 }}>
              <legend>کجا می‌فروشید؟ (هر چند مورد)</legend>
              <div className="inline-form">
                {Object.entries(CHANNELS).map(([k, v]) => (
                  <label key={k}><input type="checkbox" name="channels" value={k} defaultChecked={profile?.sales_channels.includes(k) ?? false} disabled={!prep} /> {v}</label>
                ))}
              </div>
            </fieldset>
            <label style={{ display: 'grid', gap: 4 }}>یک مشتری معمولاً هر چند وقت دوباره می‌خرد؟
              <select name="cycle" defaultValue={profile?.purchase_cycle ?? ''} disabled={!prep}>
                <option value="">نمی‌دانم (معمول این صنف)</option>
                {Object.entries(CYCLES).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
              </select>
            </label>
            <label style={{ display: 'grid', gap: 4 }}>میانگین مبلغ هر خرید به نظر شما (تومان؛ اختیاری)
              <input name="avgTicket" inputMode="numeric" defaultValue={profile?.avg_ticket == null ? '' : String(profile.avg_ticket)} placeholder="نمی‌دانم" disabled={!prep} />
              {aov.aov != null && <span className="muted">میانگین واقعی {faInt(aov.orders)} فاکتور معتبر ۹۰ روز اخیر: {faTomanCompact(aov.aov)}</span>}
            </label>
            <label style={{ display: 'grid', gap: 4 }}>مشتریانتان چه کسانی هستند؟
              <select name="customerType" defaultValue={profile?.customer_type ?? 'consumer'} disabled={!prep}>
                {Object.entries(CUSTOMER_TYPES).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
              </select>
            </label>
            <div className="inline-form">
              <label><input type="checkbox" name="hasInventory" defaultChecked={profile?.has_inventory ?? true} disabled={!prep} /> کالا در انبار نگه می‌دارم</label>
              <label><input type="checkbox" name="seasonal" defaultChecked={profile?.seasonal ?? false} disabled={!prep} /> فروشم فصلی است (مثلاً شب عید چند برابر)</label>
            </div>
            {prep ? (
              <div className="inline-form">
                <button type="submit" name="apply" value="profile" className="btn">فقط ذخیره پاسخ‌ها</button>
                <button type="submit" name="apply" value="preset" className="btn btn-primary">ذخیره و اعمال مقادیر پیشنهادی این صنف</button>
              </div>
            ) : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه می‌تواند این پاسخ‌ها را تغییر دهد.</p>}
          </form>
          {profile && (
            <>
              <div className="table-wrap">
                <table className="table-stack">
                  <caption className="muted">مرزهای فعلی و مقدار پیشنهادی برای «{INDUSTRIES[profile.industry_key]}، خرید دوباره {CYCLES[profile.purchase_cycle]}»
                    {profile.purchase_cycle === DEFAULT_CYCLE[profile.industry_key] ? ' (معمول این صنف)' : ''}</caption>
                  <thead><tr><th scope="col">تنظیم</th><th scope="col">الان</th><th scope="col">پیشنهاد این صنف</th></tr></thead>
                  <tbody>
                    {compare.map((c) => (
                      <tr key={c.param}><td>{SETTING_LABELS[c.param]}</td><td>{faInt(c.current)}</td>
                        <td>{c.current === c.preset ? 'همان' : <b>{faInt(c.preset)}</b>}</td></tr>
                    ))}
                  </tbody>
                </table>
              </div>
              <p className="muted" style={{ margin: 0 }}>
                {pending.length ? `${faInt(pending.length)} تنظیم با مقدار پیشنهادی این صنف فرق دارد؛ با «ذخیره و اعمال» یکجا عوض می‌شوند.` : 'همه تنظیم‌ها با مقدار پیشنهادی این صنف یکی است.'}
                {profile.preset_applied_at && <> آخرین اعمال: {faDate(profile.preset_applied_at.slice(0, 10))}.</>}
                {' '}مقادیر پیشنهادی برآورد مهندسی برای این نوع فروشگاه است، نه اندازه‌گیری؛ هر تغییر در سابقه ممیزی ثبت می‌شود.
              </p>
              <p className="muted" style={{ margin: 0 }}>مرز گروه‌های مشتری (رفته، در حال رفتن، ویژه، تازه‌وارد) را مستقیم و با دیدن تعداد هر گروه پیش از ذخیره، در <Link href="/customers/groups">مشتریان ← تنظیم گروه‌ها با خودتان</Link> تعیین کنید.</p>
              {kitOf(profile.industry_key)?.note && <p className="notice" style={{ margin: 0 }}>{kitOf(profile.industry_key)?.note}</p>}
              {foldedPages(profile).length > 0 && (
                <p className="muted" style={{ margin: 0 }}>در منو زیر «پیشرفته» رفته‌اند (حذف نشده‌اند): {foldedPages(profile).map((f) => `${f.label} (${f.why})`).join('، ')}.</p>
              )}
            </>
          )}
        </div></div>
      </section></details>

      <details className="settings-group" open={!!sp.msg && sp.msg!=="loyalty-saved" || undefined}><summary><strong>ویرایش متن پیام‌ها</strong></summary><section className="section" aria-labelledby="msg-h">
        <Link href="/settings/coach-copy">بازنویسی پیامک جذب با مربی رشد</Link>
        <div className="section-head"><h2 id="msg-h">متن پیام‌ها</h2><span className="muted">به زبان خود فروشگاه</span></div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <p className="muted" style={{ margin: 0 }}>
            هر پیامی که اپ برای مشتری‌ها می‌نویسد را می‌توانید با کلمه‌های خودتان بنویسید. جای‌خالی‌ها خودکار پر می‌شوند: {'{فروشگاه}'} نام فروشگاه،
            {' {کالا}'} نام کالا. متن‌ها مثل هر کمپینی بررسی می‌شوند: مهلت، کمبود یا ادعای ساختگی پذیرفته نمی‌شود. پیوند لغو پیام خودکار به آخر هر پیامک اضافه می‌شود.
          </p>
          {MESSAGE_ORDER.map((k) => messages.find((m) => `${m.msg_type}:${m.step}` === k)).filter((m): m is MessageTemplate => !!m).map((m) => {
            const key = `${m.msg_type}:${m.step}`;
            const app = m.msg_type === 'personal' ? PERSONAL_DEFAULT : (m.app_text ?? '');
            return (
              <details key={key} className="msg-kind" open={sp.msg === key || undefined}>
                <summary><strong>{MESSAGE_KINDS[key]?.label ?? key}</strong>{m.own_text ? <span className="badge success"> متن خودتان</span> : <span className="muted"> · متن اپ</span>}</summary>
                <p className="muted" style={{ margin: '6px 0' }}>{MESSAGE_KINDS[key]?.when}</p>
                <form action={messageTemplateAction} style={{ display: 'grid', gap: 6 }}>
                  <input type="hidden" name="kind" value={key} />
                  <textarea name="body" rows={3} maxLength={400} defaultValue={m.own_text ?? app} disabled={!prep} aria-label={MESSAGE_KINDS[key]?.label ?? key} />
                  <p className="muted" style={{ margin: 0 }} data-no-clamp>نمونه: {(m.own_text ?? app).replaceAll('{فروشگاه}', store).replaceAll('{کالا}', 'شال نخی').replaceAll('{رده}', 'طلایی').replaceAll('{نام}', 'مریم').replaceAll('{referral_code}', 'AB12')}</p>
                  {prep && (
                    <div className="inline-form">
                      <button type="submit" className="btn btn-primary">ذخیره</button>
                      {m.own_text && <button type="submit" name="reset" value="1" className="btn">برگشت به متن اپ</button>}
                    </div>
                  )}
                </form>
              </details>
            );
          })}
          {!prep && <p className="muted" style={{ margin: 0 }}>متن پیام‌ها را مالک فروشگاه تغییر می‌دهد.</p>}
        </div></div>
      </section></details>



      {!s ? <p className="notice">تنظیمات پیام‌رسانی برای این فروشگاه ساخته نشده است.</p> : (
        <>
          <section className="section" aria-labelledby="now-h">
            <div className="section-head"><h2 id="now-h">وضعیت فعلی</h2></div>
            <div className="chips">
              <span>ارسال پیام: {s.messaging_enabled ? 'روشن' : 'خاموش (کلید قطع اضطراری)'}</span>
              <span>سقف روزانه هر مشتری: {faInt(s.daily_message_cap)} پیام</span>
              <span>ساعت سکوت: {time(s.quiet_hours_start)} تا {time(s.quiet_hours_end)}</span>
              <span>گروه مقایسه همیشگی: {s.global_holdout_pct > 0 ? `${faDec(s.global_holdout_pct)}٪ از ${s.global_holdout_since ? faDate(s.global_holdout_since.slice(0, 10)) : '—'}` : 'خاموش'} (<Link href="/uplift#hold-h">تنظیم</Link>)</span>
            </div>
          </section>

          <details className="settings-group"><summary><strong>اعلان‌ها و خلاصه صبح</strong></summary><section className="section" aria-labelledby="notify-h">
            <div className="section-head"><h2 id="notify-h">خلاصه صبح و اعلان‌ها به مالک</h2><span className="muted">{s.owner_notify_enabled ? 'روشن' : 'خاموش'}</span></div>
            <div className="card"><div className="card-body">
              <form action={ownerNotifyAction} className="inline-form">
                <label><input type="checkbox" name="enabled" defaultChecked={s.owner_notify_enabled} disabled={!owner} /> هر صبح اگر تصمیمی منتظر است، و همان موقع اگر مشکلی در سامانه پیش آمد، خبر بده (در بله اگر وصل است، وگرنه پیامک)</label>
                <label><input type="checkbox" name="brief" defaultChecked={s.owner_brief_enabled} disabled={!owner} /> خلاصه صبح: هر روز فروش و سود دیروز و تماس‌های امروز را هم بفرست</label>
                <input type="hidden" name="baleLinked" value={s.owner_bale_linked ? '1' : '0'} />
                <label htmlFor="phone">شماره همراه مالک</label>
                <input id="phone" name="phone" inputMode="tel" dir="ltr" defaultValue={owner ? s.owner_notify_phone ?? '' : ''} disabled={!owner} placeholder="09121234567" />
                {owner && <button type="submit" className="btn">ذخیره</button>}
              </form>
              <form action={saleReminderAction} className="inline-form" style={{ marginBlockStart: 8 }}>
                <label><input type="checkbox" name="enabled" defaultChecked={s.sale_reminder_enabled} disabled={!owner} /> یادآوری شبانه در بله: شب‌هایی که فروشی ثبت نشده، به اعضایی که بله‌شان را برای ثبت فروش وصل کرده‌اند</label>
                {owner && <button type="submit" className="btn">ذخیره</button>}
              </form>
              <p className="muted" style={{ marginBlockEnd: 0 }}>پیامک فقط شمار موارد و پیوند صفحه «امروز» را دارد و هیچ اطلاعاتی از مشتریان در آن نیست؛ روزی یک بار. تأیید از گوشی در همان صفحه انجام می‌شود.</p>
              {owner && (s.owner_bale_linked
                ? <p className="muted" style={{ marginBlockEnd: 0 }}>✅ بله وصل است: اعلان‌ها و خلاصه صبح در بله می‌رسد (اگر نرسد، پیامک). برای قطع، در بله «لغو» بفرستید.</p>
                : baleOwnerLink && <p style={{ marginBlockEnd: 0 }}><a className="btn" href={baleOwnerLink} target="_blank" rel="noopener noreferrer">دریافت در بله</a> <span className="muted">پیوند را باز کنید و «شروع» را بزنید.</span></p>)}
            </div></div>
          </section></details>

          <details className="settings-group"><summary><strong>بودجه ماهانه</strong></summary><section className="section" aria-labelledby="budget-h">
            <div className="section-head"><h2 id="budget-h">بودجه ماهانه بازاریابی</h2>
              <span className="muted">{b?.budget == null ? 'بدون سقف' : `${faTomanCompact(b.remaining)} مانده از ${faTomanCompact(b.budget)}`}</span></div>
            <div className="card"><div className="card-body">
              {b && <p style={{ marginBlockStart: 0 }}>خرج این ماه: {faTomanCompact(b.spent)} (پیام {faTomanCompact(b.spent_messages)}، اعتبار خرید {faTomanCompact(b.spent_wallet_credit)})</p>}
              <form action={budgetAction} className="inline-form">
                <label htmlFor="budget">سقف ماهانه (تومان؛ خالی = بدون سقف)</label>
                <input id="budget" name="budget" inputMode="numeric" defaultValue={s.monthly_marketing_budget == null ? '' : String(s.monthly_marketing_budget)} disabled={!owner} />
                {owner && <button type="submit" className="btn">ذخیره</button>}
              </form>
              <p className="muted" style={{ marginBlockEnd: 0 }}>با سقف بودجه، پیشنهادهای تأییدشده به ترتیب «سود اضافه مورد انتظار به ازای هر تومان هزینه» اجرا می‌شوند تا بودجه تمام شود؛ بقیه تأییدشده می‌مانند و در اجرای بعدی یا ماه بعد بررسی می‌شوند. هزینه = پیام + اعتبار خرید یا تخفیف.</p>
            </div></div>
          </section></details>



          <details className="settings-group" id="g-messages">
            <summary><strong>پیام‌ها</strong><span className="muted"> · پیوند و کلیک، رسیدن پیامک، نظرسنجی، بله، تولد، زمان ارسال و استراحت مشتری</span></summary>
            <section className="section" aria-labelledby="link-h">
              <div className="section-head"><h2 id="link-h">پیوند پیام‌ها و کلیک</h2>
                <span className="muted">{s.click_url ? `${faInt(clicks.clicked)} کلیک از ${faInt(clicks.sent)} پیام ۳۰ روز اخیر` : 'پیام‌ها پیوند ندارند'}</span></div>
              <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <form action={clickUrlAction} className="inline-form">
                  <label htmlFor="clickUrl">مشتری با زدن پیوند پیام به کجا برود؟ (خالی = بدون پیوند)</label>
                  <input id="clickUrl" name="clickUrl" dir="ltr" inputMode="url" defaultValue={s.click_url ?? ''} disabled={!owner}
                    placeholder="https://instagram.com/yourshop" style={{ minInlineSize: 'min(280px, 100%)' }} />
                  {owner && <button type="submit" className="btn">ذخیره</button>}
                </form>
                <p className="muted" style={{ margin: 0 }}>
                  سایت، صفحه اینستاگرام یا پیوند واتس‌اپ (مثلاً https://wa.me/989121234567). هر پیام یک پیوند کوتاه جداگانه می‌گیرد؛ با زدن آن
                  کلیک همان پیام ثبت می‌شود و مشتری به همین نشانی می‌رود. چیزی از مشتری به آن نشانی فرستاده نمی‌شود. پیش‌نمایش‌گرهای پیام‌رسان‌ها و
                  ربات‌ها کلیک حساب نمی‌شوند. کلیک زودتر از خرید نشان می‌دهد پیام دیده و جذاب بوده است و در «عددهای مهم» (نرخ کلیک) و نتیجه کمپین‌ها می‌آید.
                  پیوند حدود {faInt(30)} نویسه به پیامک اضافه می‌کند؛ پیش‌نمایش هر کمپین شمار بخش‌ها و هزینه را با آن نشان می‌دهد.
                </p>
              </div></div>
            </section>

            <section className="section" aria-labelledby="reach-h">
              <div className="section-head"><h2 id="reach-h">رسیدن پیامک</h2>
                <span className="muted">{faInt(reach.undeliverable)} شماره از {faInt(reach.consented)} شماره با رضایت پیامک نمی‌گیرد</span></div>
              <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                {reach.undeliverable > 0 && (
                  <div className="chips">
                    <span>تبلیغات بسته نزد اپراتور: {faInt(reach.blocked)}</span>
                    <span>شماره نامعتبر: {faInt(reach.invalid_number)}</span>
                    <span>سه پیام پشت‌سرهم تحویل نشد: {faInt(reach.repeated_failure)}</span>
                  </div>
                )}
                <p className="muted" style={{ margin: 0 }}>
                  پیامک تبلیغاتی به شماره‌ای که تبلیغات را نزد اپراتور بسته، یا شماره نامعتبر، نمی‌رسد ولی هزینه دارد و اثر کمپین را کم نشان می‌دهد.
                  چنین شماره‌ای از گزارش تحویل سرویس پیامک (یا سه پیام پشت‌سرهم تحویل‌نشده) علامت می‌خورد و پیش از تقسیم آزمون و کنترل از هر دو گروه کنار می‌رود،
                  پس سنجش اثر درست می‌ماند. با عوض شدن شماره، یا از صفحه همان مشتری، علامت برداشته می‌شود.
                </p>
                <p className="muted" style={{ margin: 0 }}>
                  {optOutKeyword() ? `پیام‌ها کنار پیوند لغو، کلیدواژه «${optOutKeyword()}» خط تبلیغاتی را هم دارند.` : 'کلیدواژه لغو خط تبلیغاتی (مثلاً «لغو۱۱») روی سرور تنظیم نشده است؛ اگر سرویس پیامک شما لازم دارد، SMS_OPT_OUT_KEYWORD را تنظیم کنید.'}
                  {' '}پیام‌های خود شما (خلاصه روزانه و هشدارها) اگر SMS_SERVICE_SENDER تنظیم شود از خط خدماتی می‌روند.
                </p>
              </div></div>
            </section>

            <section className="section" aria-labelledby="fb-h">
              <div className="section-head"><h2 id="fb-h">نظرسنجی پس از خرید</h2><span className="muted">{s.feedback_enabled ? 'روشن' : 'خاموش'}</span></div>
              <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <form action={feedbackSettingsAction} className="inline-form">
                  <label><input type="checkbox" name="enabled" defaultChecked={s.feedback_enabled} disabled={!owner} /> چند روز پس از خرید، یک پرسش «چقدر راضی بودید؟» بفرست</label>
                  <label htmlFor="afterDays">چند روز بعد</label>
                  <input id="afterDays" name="afterDays" inputMode="numeric" defaultValue={String(s.feedback_after_days)} disabled={!owner} style={{ inlineSize: 60 }} />
                  <label htmlFor="reviewUrl">پیوند صفحه نظر عمومی فروشگاه (نشان، گوگل‌مپ، …؛ اختیاری)</label>
                  <input id="reviewUrl" name="reviewUrl" dir="ltr" inputMode="url" defaultValue={s.review_url ?? ''} disabled={!owner} placeholder="https://" />
                  {owner && <button type="submit" className="btn">ذخیره</button>}
                </form>
                <p className="muted" style={{ margin: 0 }}>
                  فقط به مشتری با رضایت پیامک، حداکثر هر ۹۰ روز یک بار، با همان کلید قطع، ساعت سکوت و سقف روزانه پیام‌ها. پیام یک پیوند کوتاه دارد:
                  پنج گزینه و یک توضیح اختیاری، و دکمه لغو دریافت پیام. برای پاسخ هیچ هدیه‌ای داده نمی‌شود تا نظرها واقعی بمانند.
                  با پیوند صفحه نظر عمومی، فقط از کسی که «خیلی راضی» بوده دعوت می‌شود همان را آنجا هم بنویسد (بدون هدیه).
                  نتیجه در <Link href="/kpi#k-fb">عددهای مهم</Link> و نظرهای ناراضی در «امروز» می‌آید. هر پرسش یک پیامک (معمولاً دوبخشی) هزینه دارد.
                </p>
              </div></div>
            </section>

            <section className="section" aria-labelledby="bale-h">
              <div className="section-head"><h2 id="bale-h">پیام از راه بله</h2>
                <span className="muted">{baleEnabled() ? `${faInt(bale.linked)} مشتری وصل · ${faInt(bale.sent30)} پیام ۳۰ روز اخیر` : 'روی سرور خاموش است'}</span></div>
              <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <form action={balePreferredAction} className="inline-form">
                  <label><input type="checkbox" name="on" defaultChecked={s.bale_preferred} disabled={!owner} /> پیام کمپین را برای مشتری وصل به بله از بله بفرست (اگر نرسید، پیامک)</label>
                  {owner && <button type="submit" className="btn">ذخیره</button>}
                </form>
                <p className="muted" style={{ margin: 0 }}>
                  پیام بله هزینه بخش پیامک ندارد و محدود به خط تبلیغاتی نیست، ولی ربات فقط به کسی پیام می‌دهد که خودش آن را شروع کرده باشد.
                  پیوند دعوت هر مشتری در صفحه همان مشتری است (مثلاً برای فرستادن یا چاپ QR کنار صندوق). با زدن «شروع»، رضایت بله ثبت می‌شود و با فرستادن «لغو» همان لحظه برداشته می‌شود.
                  همان کمپین و همان متن و پیوند لغو فرستاده می‌شود، پس سنجش اثر عوض نمی‌شود؛ فقط به مشتریانی که رضایت پیامک هم دارند.
                  {!baleEnabled() && ' برای روشن کردن، ربات بله و BALE_ENABLED و BALE_BOT_TOKEN روی سرور لازم است.'}
                </p>
              </div></div>
            </section>

            <section className="section" aria-labelledby="bday-h">
              <div className="section-head"><h2 id="bday-h">تبریک تولد</h2>
                <span className="muted">{s.birthday_enabled ? 'روشن' : 'خاموش'} · تاریخ تولد {faInt(bday.with_birthday)} از {faInt(bday.consented)} مشتری با رضایت پیامک ثبت شده</span></div>
              <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <Link href="/settings/birthday" className="btn">طرح هدیه تولد با انتخاب مشتری</Link>
                <form action={birthdayAction} className="inline-form">
                  <label><input type="checkbox" name="on" defaultChecked={s.birthday_enabled} disabled={!owner} /> روز تولد مشتری یک پیامک تبریک بفرست</label>
                  <label htmlFor="bdayDiscount">تخفیف تولد (درصد؛ خالی = فقط تبریک)</label>
                  <input id="bdayDiscount" name="discount" inputMode="decimal" defaultValue={s.birthday_discount_pct == null ? '' : String(s.birthday_discount_pct)} disabled={!owner} style={{ inlineSize: 70 }} />
                  {owner && <button type="submit" className="btn">ذخیره</button>}
                </form>
                <p className="muted" style={{ margin: 0 }}>
                  همیشه با پیامک (حتی برای مشتری وصل به بله). اگر تخفیف بگذارید، پیام تخفیف و مهلت واقعی ۷ روزه‌اش را می‌گوید؛ ولی مثل هر کمپین تخفیفی
                  فقط وقتی فرستاده می‌شود که سود اضافه مورد انتظارش مثبت باشد، و تخفیف بزرگ منتظر تأیید شما می‌ماند. اگر سودده نباشد، همان روز
                  دلیلش در پیشنهادها ثبت می‌شود. سالی یک بار، فقط به مشتری با رضایت پیامک که دست‌کم یک خرید دارد و در دوره استراحت پیام نیست.
                  همه تبریک‌های یک روز یک کمپین با گروه مقایسه ۲۰٪ می‌شوند تا اثرشان سنجیده شود، نه فرض.
                </p>
              </div></div>
            </section>

            <section className="section" aria-labelledby="delivery-h">
              <div className="section-head"><h2 id="delivery-h">زمان ارسال و استراحت مشتری</h2></div>
              <div className="card"><div className="card-body">
                <form action={deliverySettingsAction} style={{ display: 'grid', gap: 12 }}>
                  <label className="inline-form">
                    <input type="checkbox" name="sendTime" defaultChecked={s.send_time_optimization} disabled={!owner} />
                    ارسال در ساعت معمول خرید هر مشتری
                  </label>
                  <p className="muted" style={{ margin: 0 }}>اگر مشتری دست‌کم ۳ خرید دارد، پیام در پرتکرارترین ساعت خریدش (حداکثر ۲۴ ساعت بعد، هرگز در ساعت سکوت) فرستاده می‌شود؛ وگرنه همان لحظه. گروه مقایسه تغییری نمی‌کند، پس سنجش اثر درست می‌ماند.</p>
                  <div className="inline-form">
                    <label htmlFor="fatigueMax">استراحت پس از چند پیام بی‌پاسخ پشت‌سرهم (۰ = خاموش)</label>
                    <input id="fatigueMax" name="fatigueMax" inputMode="numeric" defaultValue={String(s.fatigue_max_unanswered)} disabled={!owner} />
                    <label htmlFor="cooldownDays">مدت استراحت (روز)</label>
                    <input id="cooldownDays" name="cooldownDays" inputMode="numeric" defaultValue={String(s.fatigue_cooldown_days)} disabled={!owner} />
                  </div>
                  <p className="muted" style={{ margin: 0 }}>پیام «بی‌پاسخ» یعنی پیامی که تا ۷ روز بعدش خرید معتبری نبوده است. مشتری خسته تا پایان استراحت در هیچ کمپین و پیشنهادی قرار نمی‌گیرد؛ این کار جلوی لغو اشتراک و شکایت را می‌گیرد.</p>
                  {owner ? <div><button type="submit" className="btn btn-primary">ذخیره</button></div> : <p className="muted">فقط مالک فروشگاه می‌تواند این تنظیمات را تغییر دهد.</p>}
                </form>
              </div></div>
            </section>
          </details>


          {owner && (
          <details className="settings-group" id="g-shop">
          <summary><strong>اتصال فروشگاه اینترنتی</strong><span className="muted"> · ووکامرس یا هر سامانه دیگر</span></summary>
          <section className="section" aria-labelledby="shop-h">
            <div className="section-head"><h2 id="shop-h">اتصال فروشگاه اینترنتی</h2>
              <span className="muted">{webhooksOn ? 'دریافت سفارش روی سرور فعال است' : 'دریافت سفارش روی سرور خاموش است'}</span></div>
            <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
              <p className="muted" style={{ margin: 0 }}>
                سفارش‌های فروشگاه (ووکامرس یا هر سامانه‌ای که JSON امضاشده بفرستد) خودکار وارد می‌شوند؛ همان بررسی‌های ورود فایل روی آن‌ها انجام می‌شود.
                مشتری جدید بدون رضایت پیامک ثبت می‌شود (لغو اشتراک از فروشگاه اعمال می‌شود). سفارش قدیمی‌تر هرگز روی نسخه تازه‌تر نمی‌نشیند. کالایی که کدش اینجا تعریف نشده باشد، سفارشش رد و در «ورود داده» گزارش می‌شود.
              </p>
              {!webhooksOn && <p className="notice" style={{ margin: 0 }}>کلید اصلی و کلید روشن/خاموش سراسری روی سرور تنظیم نشده‌اند؛ تا آن زمان هیچ سفارشی پذیرفته نمی‌شود.</p>}
              {shops.length === 0 ? <p className="muted" style={{ margin: 0 }}>هنوز اتصالی ساخته نشده است.</p> : (
                <ul className="today-list">
                  {shops.map((c) => (
                    <li key={c.id} style={{ display: 'grid', gap: 6, minWidth: 0 }}>
                      <div><b>{c.name}</b> · {c.kind === 'woocommerce' ? 'ووکامرس' : 'عمومی (JSON)'} · {c.enabled ? 'روشن' : 'خاموش'}</div>
                      <div className="muted">
                        دریافت‌شده: {faInt(c.events_received)} · واردشده: {faInt(c.processed)} · منتظر نهایی شدن سفارش: {faInt(c.skipped)}
                        {' '}· در صف: {faInt(c.queued)} · خطا: {faInt(c.failed)} · ردیف‌های ردشده: {faInt(c.rejected_rows)}
                        {c.last_event_at && <> · آخرین سفارش: {faDate(c.last_event_at)}</>}
                      </div>
                      {c.last_error && <div className="notice">آخرین خطا: {c.last_error}</div>}
                      {webhooksOn && (
                        <details>
                          <summary>نشانی و کلید امضا</summary>
                          <div style={{ display: 'grid', gap: 4, direction: 'ltr', textAlign: 'left', minWidth: 0 }}>
                            <code style={{ wordBreak: 'break-all' }}>{base}/api/webhooks/shop/{c.id}</code>
                            <code style={{ wordBreak: 'break-all' }}>{shopWebhookSecret(master, c.id, c.secret_version)}</code>
                          </div>
                          <p className="muted">{c.kind === 'woocommerce'
                            ? 'در ووکامرس: تنظیمات ← پیشرفته ← وب‌هوک‌ها؛ موضوع «سفارش به‌روزرسانی شد»، نشانی و کلید بالا را وارد کنید.'
                            : 'سرصفحه X-Signature برابر sha256= و HMAC-SHA256 بدنه با این کلید (hex)؛ X-Delivery-Id یکتا برای هر ارسال؛ فیلد sent_at (زمان ارسال) در بدنه.'}</p>
                        </details>
                      )}
                      <div className="inline-form">
                        <form action={shopIntegrationAction}><input type="hidden" name="id" value={c.id} />
                          <input type="hidden" name="op" value={c.enabled ? 'disable' : 'enable'} />
                          <button className="btn" type="submit">{c.enabled ? 'خاموش کن' : 'روشن کن'}</button></form>
                        <form action={shopIntegrationAction}><input type="hidden" name="id" value={c.id} />
                          <input type="hidden" name="op" value="rotate" />
                          <button className="btn" type="submit">کلید تازه (کلید قبلی فوراً باطل می‌شود)</button></form>
                      </div>
                    </li>
                  ))}
                </ul>
              )}
              <form action={createShopAction} className="inline-form">
                <label>نوع <select name="kind" defaultValue="woocommerce"><option value="woocommerce">ووکامرس</option><option value="generic">عمومی (JSON)</option></select></label>
                <label>نام <input name="name" required minLength={2} maxLength={60} placeholder="فروشگاه سایت" /></label>
                <button className="btn" type="submit">ساخت اتصال (خاموش)</button>
              </form>
            </div></div>
          </section>
          </details>
          )}
        </>
      )}

      <details className="settings-group" id="g-analysis">
        <summary><strong>تحلیل و هزینه‌ها</strong><span className="muted"> · تورم، تنظیم خودکار مرزها، هزینه خدمت‌رسانی{calib.some((c) => c.status === 'pending') ? ` · ${faInt(calib.filter((c) => c.status === 'pending').length)} پیشنهاد منتظر تصمیم` : ''}</span></summary>
        <section className="section" aria-labelledby="infl-h">
          <div className="section-head"><h2 id="infl-h">حذف اثر تورم در تحلیل مشتری</h2><span className="muted">{infl ? 'روشن' : 'خاموش'}</span></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
            <form action={inflationAdjustAction} className="inline-form">
              <label><input type="checkbox" name="on" defaultChecked={infl} disabled={!owner} /> خریدهای گذشته مشتری به قیمت امروز حساب شود</label>
              {owner && <button type="submit" className="btn">ذخیره</button>}
            </form>
            <p className="muted" style={{ margin: 0 }}>
              با تورم، خرید پارسال مشتری با همان سبد امروز کمتر به نظر می‌آید و امتیاز مبلغ (M) و ارزش عمر مشتری به نفع مشتریان تازه کج می‌شود.
              وقتی روشن است، در بازه‌های با زنجیره کامل قیمت تا ۳۶ دوره قبل، مبلغ و سود فاکتور با شاخص قیمت خود فروشگاه به تومان امروز برده می‌شود (شاخص و رشد واقعی در
              {' '}<Link href="/kpi#k-real">عددهای مهم</Link>). بلافاصله در صفحه‌ها و از شب بعد در پیشنهادها اعمال می‌شود؛ بازه‌های فاقد شاخص معتبر اسمی باقی می‌مانند. خود فاکتورها و سود ثبت‌شده تغییر نمی‌کنند. هر تغییر در سابقه ممیزی ثبت می‌شود.
            </p>
          </div></div>
        </section>

        <section className="section" aria-labelledby="calib-h">
          <div className="section-head"><h2 id="calib-h">پیشنهادهای تنظیم خودکار</h2>
            <span className="muted">{calib.some((c) => c.status === 'pending') ? `${faInt(calib.filter((c) => c.status === 'pending').length)} پیشنهاد منتظر تصمیم` : 'پیشنهادی منتظر نیست'}</span></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
            <p className="muted" style={{ margin: 0 }}>
              هر شب سامانه از فروش خود شما می‌سنجد مشتریانتان واقعاً هر چند وقت برمی‌گردند و کالاهایتان چقدر بین دو فروش می‌مانند.
              اگر نتیجه دست‌کم ۲۰٪ با تنظیم فعلی فرق کند و داده کافی باشد (دست‌کم ۱۰۰ نمونه)، اینجا پیشنهاد می‌شود. تا تأیید نکنید چیزی عوض نمی‌شود؛
              پیشنهادی که رد کنید تا ۹۰ روز دوباره مطرح نمی‌شود.
            </p>
            {calib.length === 0 ? <p className="muted" style={{ margin: 0 }}>هنوز پیشنهادی ساخته نشده است (داده کافی نیست یا تنظیم فعلی با داده شما می‌خواند).</p> : (
              <ul className="today-list">
                {calib.map((c) => {
                  const t = calibrationText(c);
                  return (
                    <li key={c.id} style={{ display: 'grid', gap: 6, minWidth: 0 }}>
                      <div><b>{t.title}</b> · <span className={`badge ${c.status === 'pending' ? 'info' : c.status === 'approved' ? 'success' : 'warning'}`}>
                        {c.status === 'pending' ? 'منتظر تصمیم' : c.status === 'approved' ? 'تأیید و اعمال شد' : 'رد شد'}</span></div>
                      <div>{t.change}</div>
                      <div className="muted">{t.evidence} (سنجش {faDate(c.as_of)})</div>
                      {c.decision_note && <div className="muted">دلیل: {c.decision_note}</div>}
                      {c.status === 'pending' && owner && (
                        <form action={decideCalibrationAction} className="inline-form">
                          <input type="hidden" name="calibrationId" value={c.id} />
                          <input name="note" placeholder="دلیل (برای رد لازم)" aria-label={`دلیل تصمیم: ${t.title}`} maxLength={500} />
                          <button type="submit" name="decision" value="approve" className="btn btn-primary">تأیید و اعمال</button>
                          <button type="submit" name="decision" value="reject" className="btn">رد</button>
                        </form>
                      )}
                    </li>
                  );
                })}
              </ul>
            )}
          </div></div>
        </section>

        {s && (
        <section className="section" aria-labelledby="cost-h">
          <div className="section-head"><h2 id="cost-h">هزینه خدمت‌رسانی به مشتری</h2>
            <span className="muted">{faInt([cost.ship_cost_per_order, cost.payment_fee_pct, cost.cod_fee_per_order, cost.return_cost_per_order, cost.holding_cost_pct_month].filter((x) => x != null).length)} از ۵ هزینه وارد شده</span></div>
          <div className="card"><div className="card-body">
            {costErr && <p className="notice danger-notice" role="alert">{costErr}</p>}
            <form action={costSettingsAction} style={{ display: 'grid', gap: 12, maxInlineSize: 520 }}>
              {([
                ['ship', 'هزینه ارسال هر سفارش که به پیک یا پست می‌پردازید (تومان)', cost.ship_cost_per_order],
                ['fee', 'کارمزد درگاه پرداخت (درصد از مبلغ پرداخت آنلاین)', cost.payment_fee_pct],
                ['cod', 'کارمزد هر سفارش پرداخت در محل (تومان)', cost.cod_fee_per_order],
                ['ret', 'هزینه هر سفارش مرجوعی: ارسال برگشت و رسیدگی (تومان)', cost.return_cost_per_order],
                ['hold', 'هزینه نگهداری موجودی در ماه: سرمایه خوابیده، انبار، کهنگی (درصد از بهای تمام‌شده)', cost.holding_cost_pct_month],
              ] as const).map(([name, label, value]) => (
                <label key={name} style={{ display: 'grid', gap: 4 }}>{label}
                  <input name={name} inputMode="decimal" defaultValue={value == null ? '' : String(value)} placeholder="وارد نشده" disabled={!owner} />
                </label>
              ))}
              {owner && <div><button type="submit" className="btn">ذخیره</button></div>}
            </form>
            <p className="muted" style={{ marginBlockEnd: 0 }}>
              سود واقعی هر مشتری = سود خالص فاکتورها + هزینه ارسال دریافتی − هزینه ارسال پرداختی − کارمزدها − هزینه مرجوعی‌ها − هزینه پیام‌ها.
              هزینه‌ای که وارد نشده صفر حساب می‌شود و در جزئیات هر مشتری «وارد نشده» نوشته می‌شود. ارزش عمر مشتری با همین سود واقعی حساب می‌شود
              و مشتری تکراری که با این هزینه‌ها زیان‌ده است در کمپین‌های تخفیف، هدیه یا اعتبار خرید شرکت داده نمی‌شود.
              کارمزد درگاه فقط برای فاکتورهایی حساب می‌شود که روش پرداختشان «آنلاین» ثبت شده است.
              هزینه نگهداری موجودی در برنامه تخفیف پله‌ای کالاهای راکد (<Link href="/pricing">قیمت و تخفیف</Link>) به کار می‌رود.
            </p>
          </div></div>
        </section>
        )}
      </details>
    </main>
  );
}
