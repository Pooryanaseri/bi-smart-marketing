'use client';

import { useEffect, useMemo, useState } from 'react';
import { faDate, faDec, faInt, faTomanCompact } from '@/lib/format';

export interface ChartPoint { day: string; revenue: number; net_profit: number; orders: number }

// the drawing width follows the screen: a 720-unit chart squeezed to a phone made 11-unit labels ~4 px
const WIDE = 720, NARROW = 360, H = 220, PAD = { top: 12, right: 12, bottom: 26, left: 44 };
const MILLION = 1_000_000;
const SERIES = [
  { key: 'revenue', label: 'درآمد', color: 'var(--series-1)' },
  { key: 'net_profit', label: 'سود خالص', color: 'var(--series-2)' },
] as const;

function niceMax(v: number): number {
  if (v <= 0) return 1;
  const p = 10 ** Math.floor(Math.log10(v));
  return [1, 2, 2.5, 5, 10].map((m) => m * p).find((x) => x >= v) ?? 10 * p;
}

/** Daily revenue and net profit (same unit, one axis). Hover shows the day; a table view sits below. */
export function SalesChart({ points }: { points: ChartPoint[] }) {
  const [hover, setHover] = useState<number | null>(null);
  const [narrow, setNarrow] = useState(false);
  useEffect(() => {
    const m = window.matchMedia('(max-width: 600px)');
    const f = () => setNarrow(m.matches);
    f();
    m.addEventListener('change', f);
    return () => m.removeEventListener('change', f);
  }, []);
  const W = narrow ? NARROW : WIDE;
  const { x, y, max, ticks } = useMemo(() => {
    const max = niceMax(Math.max(1, ...points.map((p) => Math.max(p.revenue, p.net_profit))));
    const iw = W - PAD.left - PAD.right, ih = H - PAD.top - PAD.bottom;
    const x = (i: number) => PAD.left + (points.length <= 1 ? iw / 2 : (i / (points.length - 1)) * iw);
    const y = (v: number) => PAD.top + ih - (Math.max(v, 0) / max) * ih;
    return { x, y, max, ticks: (narrow ? [0, 0.5, 1] : [0, 0.25, 0.5, 0.75, 1]).map((t) => t * max) };
  }, [points, W, narrow]);
  if (points.length === 0) return <div className="empty">در این بازه فروشی ثبت نشده است.</div>;
  const path = (k: 'revenue' | 'net_profit') => points.map((p, i) => `${i ? 'L' : 'M'}${x(i).toFixed(1)},${y(p[k]).toFixed(1)}`).join(' ');
  const onMove = (e: React.PointerEvent<SVGSVGElement>) => {
    const r = e.currentTarget.getBoundingClientRect();
    const px = ((e.clientX - r.left) / r.width) * W;
    const i = Math.round(((px - PAD.left) / (W - PAD.left - PAD.right)) * (points.length - 1));
    setHover(Math.max(0, Math.min(points.length - 1, i)));
  };
  const h = hover === null ? null : points[hover];
  return (
    <div className="chart">
      <div className="chart-legend" aria-hidden>
        <span className="muted">محور: میلیون تومان</span>
        {SERIES.map((s) => <span key={s.key}><i style={{ background: s.color }} />{s.label}</span>)}
      </div>
      <div className="chart-frame" dir="ltr">
        <svg viewBox={`0 0 ${W} ${H}`} role="img"
          aria-label={`درآمد و سود خالص روزانه؛ بیشینه محور ${faTomanCompact(max)}`}
          onPointerMove={onMove} onPointerLeave={() => setHover(null)}>
          {ticks.map((t) => (
            <g key={t}>
              <line x1={PAD.left} x2={W - PAD.right} y1={y(t)} y2={y(t)} className="chart-grid" />
              <text x={PAD.left - 8} y={y(t)} className="chart-axis" textAnchor="end" dominantBaseline="middle">{faDec(t / MILLION)}</text>
            </g>
          ))}
          {[0, Math.floor((points.length - 1) / 2), points.length - 1].map((i) => (
            <text key={i} x={x(i)} y={H - 6} className="chart-axis" textAnchor="middle">{faDate(points[i].day).split(' ').slice(0, 2).join(' ')}</text>
          ))}
          {SERIES.map((s) => <path key={s.key} d={path(s.key)} fill="none" stroke={s.color} strokeWidth={2} strokeLinejoin="round" strokeLinecap="round" />)}
          {h && hover !== null && (
            <g>
              <line x1={x(hover)} x2={x(hover)} y1={PAD.top} y2={H - PAD.bottom} className="chart-crosshair" />
              {SERIES.map((s) => <circle key={s.key} cx={x(hover)} cy={y(h[s.key])} r={4} fill={s.color} stroke="var(--surface)" strokeWidth={2} />)}
            </g>
          )}
        </svg>
        {h && hover !== null && (
          <div className="chart-tip" role="status" style={{ left: `${(x(hover) / W) * 100}%` }}>
            <strong>{faDate(h.day)}</strong>
            {SERIES.map((s) => <div key={s.key}><i style={{ background: s.color }} />{s.label}: {faTomanCompact(h[s.key])}</div>)}
            <div className="muted">{faInt(h.orders)} سفارش</div>
          </div>
        )}
      </div>
      <details className="evidence">
        <summary>نمایش جدول</summary>
        <div className="table-wrap"><table>
          <thead><tr><th>روز</th><th className="num">درآمد</th><th className="num">سود خالص</th><th className="num">سفارش</th></tr></thead>
          <tbody>{points.map((p) => (
            <tr key={p.day}><td>{faDate(p.day)}</td><td className="num">{faTomanCompact(p.revenue)}</td><td className="num">{faTomanCompact(p.net_profit)}</td><td className="num">{faInt(p.orders)}</td></tr>
          ))}</tbody>
        </table></div>
      </details>
    </div>
  );
}
