import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { getCounterFacts } from '@/modules/quick-sale';
import { counterPitch } from '@/lib/counter-pitch.mjs';
import { PrintButton } from '../../accounting/invoices/[id]/print-button';

export const dynamic = 'force-dynamic';

/** A card for the counter: what the customer gets for their number, only what is on in this store (GR-05). */
export default async function CounterCardPage() {
  const claims = await getSessionClaims('/sell');
  if (!claims) redirect('/');
  const { store, facts } = await withTenant(claims, async (db) => ({
    store: (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '',
    facts: await getCounterFacts(db),
  }));
  const pitch = counterPitch(facts);
  return (
    <main className="shell counter-print">
      <header className="topbar"><div><h1>برگه پیشخوان</h1><div className="muted">چاپ کنید و کنار صندوق بگذارید</div></div>
        <div className="topbar-actions"><PrintButton /></div></header>
      {pitch.say ? (
        <section className="counter-card">
          <div className="counter-store">{store}</div>
          <div className="counter-ask">شماره همراهتان را به ما بگویید</div>
          <ul>{pitch.benefits.map((b) => <li key={b}>{b}</li>)}</ul>
          <div className="counter-note">پیامک تبلیغی فقط با رضایت خودتان؛ هر وقت خواستید با یک پیام لغو می‌شود.</div>
        </section>
      ) : <p className="notice">هنوز چیزی برای مشتری در برابر شماره‌اش روشن نیست (رسید دیجیتال یا باشگاه مشتریان)؛ برگه‌ای برای چاپ نیست.</p>}
    </main>
  );
}
