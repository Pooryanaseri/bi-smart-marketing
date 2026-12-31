import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { customerGroups, type GroupBounds, type GroupsPreview } from '@/modules/customer-intelligence';
import { GroupsForm } from './groups-form';

export const dynamic = 'force-dynamic';

/** «تنظیم گروه‌ها با خودتان» (0167): the customer groups' boundaries, previewed (?pv=1&…) before the owner saves them. */
export default async function CustomerGroupsPage({ searchParams }: {
  searchParams: Promise<{ saved?: string; pv?: string; ar?: string; ch?: string; fh?: string; nm?: string; tp?: string }>;
}) {
  const claims = await getSessionClaims('/customers/groups');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const int = (v?: string) => { const n = Number((v ?? '').replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)))); return Number.isInteger(n) ? n : NaN; };
  const asked: GroupBounds | null = sp.pv === '1'
    ? { atRisk: int(sp.ar), churned: int(sp.ch), fHigh: int(sp.fh), newMax: int(sp.nm), topPct: int(sp.tp) } : null;
  const typed = asked != null && !Object.values(asked).some((v) => Number.isNaN(v));
  const data = await withTenant(claims, async (db) => ({
    bounds: (await db.query<{ at_risk: number; churned: number; f_high: number; new_max: number; top: number }>(`SELECT
        coalesce(a.r_at_risk_days, 90) AS at_risk, coalesce(a.r_churned_days, 180) AS churned, coalesce(a.f_high, 4) AS f_high,
        coalesce(a.new_max_orders, 2) AS new_max, round((1 - coalesce(a.m_high_percentile, 0.75)) * 100)::int AS top
      FROM (SELECT 1) one LEFT JOIN public.analytics_settings a ON true`)).rows[0],
    // the boundaries measured from this store's own repeat purchases (0094), when they differ from the current ones
    measured: (await db.query<{ at_risk: number; churned: number; gaps: number; customers: number; p80: number; p95: number }>(`SELECT
        (p.proposed_values ->> 'r_at_risk_days')::int AS at_risk, (p.proposed_values ->> 'r_churned_days')::int AS churned,
        (p.evidence ->> 'gaps')::int AS gaps, (p.evidence ->> 'customers')::int AS customers, (p.evidence ->> 'p80')::int AS p80, (p.evidence ->> 'p95')::int AS p95
      FROM public.calibration_proposals p WHERE p.kind = 'recency' AND p.status = 'pending' ORDER BY p.created_at DESC LIMIT 1`)).rows[0] ?? null,
  }));
  let preview: GroupsPreview | null = null, error: string | null = asked && !typed ? 'عددها را کامل و بدون اعشار بنویسید.' : null;
  if (asked && typed) {
    try { preview = await withTenant(claims, (db) => customerGroups(db, asked, false)); }
    catch (e) { const m = (e as Error).message ?? ''; error = /[آ-ی]/.test(m) ? m : 'این مرزها پذیرفته نشد.'; }
  }
  const current: GroupBounds = { atRisk: data.bounds.at_risk, churned: data.bounds.churned, fHigh: data.bounds.f_high, newMax: data.bounds.new_max, topPct: data.bounds.top };
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تنظیم گروه‌های مشتری</h1>
          <div className="muted">مرز «در حال رفتن»، «رفته»، «مشتری ویژه» و «تازه‌وارد» را خودتان تعیین کنید</div>
        </div>
        <div className="topbar-actions"><Link href="/customers" className="btn">برگشت به مشتریان</Link></div>
      </header>
      <GroupsForm bounds={typed ? asked : current} preview={preview} owner={claims.seller_role === 'owner'}
        saved={sp.saved === '1'} error={error} measured={data.measured} />
    </main>
  );
}
