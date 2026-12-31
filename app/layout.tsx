import {createHash} from 'node:crypto';
import {PilotClock} from './pilot-clock';
import {hiddenTools} from '@/lib/owner-menu';
import { permitted } from '@/lib/support-policy';
import type { Metadata, Viewport } from 'next';
import { registerSession, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { readFlash } from '@/lib/flash';
import { foldedPages } from '@/lib/business-profile.mjs';
import { activeAnalysisSummary } from '@/modules/goals';
import { toman } from '@/lib/explain.mjs';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { mySupportStores } from '@/modules/support';
import { switchStoreAction, returnSupportDeskAction } from './support/actions';
import { authProvider } from '@/lib/local-auth.mjs';
import { AppShell, type Billing, type SetupStep } from './app-shell';
import { FlashNotice } from './flash-notice';
import { SwRegister } from './sw-register';
import { BRAND } from '@/lib/brand.mjs';
import './globals.css';
import './phone.css';

export const metadata: Metadata = {
  title: `${BRAND.name} | ${BRAND.short}`,
  description: `${BRAND.tagline}. ثبت فروش، شناخت مشتری و پیشنهادهای سودآور.`,
  applicationName: BRAND.name,
  appleWebApp: { capable: true, title: BRAND.name, statusBarStyle: 'default' },
  icons: { icon: '/icons/icon-192.png', apple: '/icons/apple-touch-icon.png' },
};
export const viewport: Viewport = {
  width: 'device-width', initialScale: 1, viewportFit: 'cover', interactiveWidget: 'resizes-content',
  themeColor: [{ media: '(prefers-color-scheme: light)', color: '#0f766e' }, { media: '(prefers-color-scheme: dark)', color: '#0b1220' }],
};

/** The store's name for the frame; a signed-out visitor (or a session without a store) gets the bare page. */
async function frame(): Promise<{ pilot:string|null; monitor:boolean; blocked:string[]; goalSummary: string | null; storeName: string; isOwner: boolean; seesOwner: boolean; folded: string[]; industry: string | null; hasProfile: boolean; billing: Billing | null; setup: SetupStep[] | null; isOperator: boolean; workerStopped: number | null; supportStores: {seller_id:string;name:string;current:boolean}[] } | null> {
  const { claims, restricted,blocked } = await registerSession();
  if (!claims || restricted || claims.kimia_team) return null;
  try {
    // the menu follows the kind of store (0093): pages it rarely needs fold into «پیشرفته»
    // the subscription (0116) and, for a store that signed up, the first steps until they are done
    const seesOwner = seesOwnerViews(claims);
    const { r, active, supportStores } = await withTenant(claims, async db => {
      const r = (await db.query(`SELECT s.name, to_jsonb(p) AS profile,
        to_regprocedure('public.support_role_live()') IS NOT NULL AS monitor_ready,
        app.subscription_state(s.id) AS sub, app.is_operator() AS operator,
        EXISTS (SELECT 1 FROM public.products) AS has_products,
        EXISTS (SELECT 1 FROM public.v_valid_invoices) AS has_invoices,
        public.worker_stopped_minutes() AS worker_stopped
      FROM public.sellers s LEFT JOIN public.business_profiles p ON p.seller_id = s.id LIMIT 1`)).rows[0];
      if(r&&claims.seller_role==='owner'){
        await db.query('SAVEPOINT menu_signals');
        try{
          r.signals=(await db.query(`SELECT
           exists(select from public.abandoned_checkouts) web,
           exists(select from public.preorders) orders,
           exists(select from public.wholesale_settings) bulk,
           exists(select from public.competitor_tracking where status <> 'removed' and current_price>0 and checked_at is not null) prices,
           exists(select from public.product_affinity_rules) pairs,
           exists(select from public.acc_cheques) or exists(select from public.coach_reviews where kind='profile' and body->>'model' in ('credit','mixed')) credit,
           exists(select from public.analytics_settings where cardinality(tourist_peak_months)>0 and tourist_peak_months <> array[10,11]::smallint[]) season,
           (select count(*)>=20 and count(distinct (purchased_at at time zone 'Asia/Tehran')::date)>=4
             from (select purchased_at from public.v_valid_invoices where status='completed' and purchased_at>=now()-interval '90 days' order by purchased_at desc limit 2000) recent) hours`)).rows[0];
        } catch(e) {
          await db.query('ROLLBACK TO SAVEPOINT menu_signals');
          console.warn('Menu signals unavailable',(e as {code?:string}).code);
        } finally {await db.query('RELEASE SAVEPOINT menu_signals')}
      }
      if(r?.monitor_ready)
        r.monitor=(await db.query("SELECT public.support_role_live() IN ('lead','admin') AS allowed")).rows[0].allowed;
      return { r, supportStores:claims.seller_role==='support'&&authProvider()==='local'?await mySupportStores(db):[], active: r?.name && seesOwner && permitted(blocked,'goal') ? await activeAnalysisSummary(db, analyticsAsOf()) : null };
    });
    if (!r?.name) return null;
    const folded=foldedPages(r.profile).map((f) => f.href);
    const isOwner = claims.seller_role === 'owner';
    const goalSummary = active ? [
      `هدف ${active.horizon.toLocaleString('fa-IR')} ماهه`,
      active.revenueLeft == null ? 'هدف درآمد تعیین نشده' : 'مانده درآمد '+toman(active.revenueLeft),
      active.profitLeft == null ? 'هدف سود تعیین نشده' : 'مانده سود '+toman(active.profitLeft),
    ].join(' · ') : null;
    const setup: SetupStep[] = [
      { key: 'profile', done: r.profile != null, text: 'نوع کسب‌وکار را مشخص کنید (دو دقیقه)', href: '/settings#profile-h' },
      { key: 'products', done: r.has_products, text: 'کالاها را اضافه کنید (یکی‌یکی یا از فایل)', href: '/products' },
      { key: 'invoices', done: r.has_invoices, text: 'مسیر شروع را بر اساس سابقه فروشگاه انتخاب کنید', href: '/service-review' },
    ];
    return {
      pilot:isOwner||claims.seller_role==='support'?createHash('sha256').update(claims.sub+'|'+claims.seller_role+(isOwner?claims.seller_id:'')).digest('hex'):null,
      monitor:r.monitor===true, blocked, supportStores, goalSummary, storeName: r.name, isOwner, seesOwner, folded:isOwner?hiddenTools(r.profile,r.signals??{},folded):folded, industry: r.profile?.industry_key ?? null, hasProfile: r.profile != null,
      billing: r.sub?.state && r.sub.state !== 'unmanaged' ? { state: r.sub.state, endsAt: r.sub.ends_at, stopsAt: r.sub.stops_at } : null,
      setup: isOwner && r.sub?.state !== 'unmanaged' && setup.some((x) => !x.done) ? setup : null,
      isOperator: r.operator === true,
      // 0172: a scheduler that was running and stopped (the owner only): nothing else can alert then
      workerStopped: blocked.includes("status") || r.worker_stopped == null ? null : Number(r.worker_stopped),
    };
  } catch {
    return null;                                             // the page itself reports a database problem
  }
}

/** A production deployment whose analysis date is pinned by ANALYTICS_AS_OF (the demo setting of old) to another day:
 *  the owner is told why the app's dates are not today's. */
function pinnedAsOf(): string | null {
  const pinned = process.env.ANALYTICS_AS_OF?.trim();
  return process.env.NODE_ENV === 'production' && pinned && pinned !== businessToday() ? pinned : null;
}

export default async function RootLayout({ children }: { children: React.ReactNode }) {
  const [f, flash] = await Promise.all([frame(), readFlash()]);
  return (
    <html lang="fa" dir="rtl">
      <head>
        {/* self-hosted fonts (see globals.css): fetch the Persian files first so text does not reflow */}
        <link rel="preload" href="/fonts/vazirmatn-arabic-wght-normal.woff2" as="font" type="font/woff2" crossOrigin="" />
        <link rel="preload" href="/fonts/estedad-arabic-wght-normal.woff2" as="font" type="font/woff2" crossOrigin="" />
      </head>
      <body>
        <SwRegister />
        {f
          ? <AppShell monitor={f.monitor} blocked={f.blocked} goalSummary={f.goalSummary} pinnedAsOf={pinnedAsOf()} storeName={f.storeName} isOwner={f.isOwner} seesOwner={f.seesOwner} folded={f.folded} industry={f.industry} askProfile={f.isOwner && !f.hasProfile && !f.setup} billing={f.billing} setup={f.setup} isOperator={f.isOperator} workerStopped={f.workerStopped} supportPicker={f.supportStores.length>0?<div className="shell-top kimia-context support-context"><div><strong>{f.storeName}</strong><small> · شما در جایگاه مربی هستید؛ محدودیت‌های مالک اعمال می‌شود.</small></div><form action={switchStoreAction} className="portfolio-switch"><label htmlFor="portfolio-store">تغییر کسب‌وکار</label><select id="portfolio-store" name="seller" key={f.supportStores.find(s=>s.current)?.seller_id} defaultValue={f.supportStores.find(s=>s.current)?.seller_id} required>{f.supportStores.map(s=><option key={s.seller_id} value={s.seller_id}>{s.name}</option>)}</select><button className="btn" type="submit">ورود</button></form><form action={returnSupportDeskAction}><button className="btn">بازگشت به میز کار</button></form></div>:null} notice={<FlashNotice flash={flash} />}>{f.pilot&&<PilotClock key={f.pilot} scope={f.pilot}/>}{children}</AppShell>
          : <><FlashNotice flash={flash} />{children}</>}
      </body>
    </html>
  );
}
