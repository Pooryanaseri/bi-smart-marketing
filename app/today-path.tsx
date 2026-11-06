import Link from 'next/link';
import { todayPath } from '@/lib/today-path.mjs';

/** «مسیر امروز» at the top of the home page: the day's steps in order, each ✓ when done; the next one stands out. */
export function TodayPath(props: Parameters<typeof todayPath>[0]) {
  const { steps, next } = todayPath(props);
  return (
    <nav className="card today-path" aria-labelledby="path-h">
      <div className="card-body">
        <div className="today-path-head">
          <h2 id="path-h">مسیر امروز</h2>
          <span className="muted">{next ? <>قدم بعدی: <strong>{next}</strong></> : 'همه قدم‌های امروز انجام شد 👏'}</span>
          <Link href="/guide" className="muted">راهنما</Link>
        </div>
        <ol className="today-steps">
          {steps.map((s) => (
            <li key={s.key} className={s.done ? 'done' : s.text === next ? 'next' : undefined}>
              <Link href={s.href}><span className="step-mark" aria-hidden>{s.done ? '✓' : ''}</span>{s.text}</Link>
              <span className="muted">{s.note}</span>
            </li>
          ))}
        </ol>
      </div>
    </nav>
  );
}
