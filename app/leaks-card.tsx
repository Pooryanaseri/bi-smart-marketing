import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { LEAK_FA, type Leaks } from '@/modules/leaks';

/** Home, owner only, only when something leaked (0147): the total and the biggest leak, details on /leaks. */
export function LeaksCard({ r }: { r: Leaks }) {
  if (!(r.total > 0)) return null;
  const top = [...r.leaks].sort((a, b) => b.amount - a.amount)[0];
  return (
    <section className="card leaks-card" aria-labelledby="leaks-h">
      <div className="card-body" style={{ display: 'grid', gap: 6 }}>
        <h2 id="leaks-h" style={{ margin: 0 }}>🚰 نشتی سود ۳۰ روز اخیر: {toman(r.total)}</h2>
        <p style={{ margin: 0 }}>بیشترینش: {LEAK_FA[top.key].title} ({toman(top.amount)}).</p>
        <p style={{ margin: 0 }}><Link href="/leaks">ببینید کجا و چطور جلویش را بگیرید</Link></p>
      </div>
    </section>
  );
}
