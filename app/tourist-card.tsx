import Link from 'next/link';
import type { Favorite } from '@/modules/tourist';

/** Home, only in the tourist season (0148): what tourists buy most, and the page with the price tags. */
export function TouristCard({ inSeason, favorites }: { inSeason: boolean; favorites: Favorite[] }) {
  if (!inSeason || !favorites.length) return null;
  return (
    <section className="card goal-card" aria-labelledby="tourist-h">
      <div className="card-body" style={{ display: 'grid', gap: 6 }}>
        <h2 id="tourist-h" style={{ margin: 0 }}>🧳 فصل گردشگری است</h2>
        <p style={{ margin: 0 }}>جلوی چشم بگذارید: {favorites.slice(0, 3).map((f) => f.name).join('، ')}.</p>
        <p style={{ margin: 0 }}><Link href="/tourist">بسته سوغاتی و برچسب قیمت سه‌زبانه</Link></p>
      </div>
    </section>
  );
}
