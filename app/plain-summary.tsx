import Link from 'next/link';
import type { ReactNode } from 'react';

/**
 * A number explained for the owner, not for an analyst: one bold sentence, the reasons, the next step.
 * tone colours the edge (good green, bad red, neutral grey) so the verdict is seen before it is read.
 */
export function PlainSummary({ title, tone, headline, reasons = [], next, link, children }: {
  title: string; tone: 'good' | 'bad' | 'flat' | 'none'; headline: ReactNode; reasons?: ReactNode[]; next?: string | null; link?: string | null; children?: ReactNode;
}) {
  const mark = tone === 'good' ? '▲' : tone === 'bad' ? '▼' : '●';
  return (
    <section className={`card plain-summary tone-${tone}`} aria-label={title}>
      <div className="card-body">
        <div className="plain-title"><span className="plain-mark" aria-hidden>{mark}</span>{title}</div>
        <p className="plain-headline">{headline}</p>
        {reasons.length > 0 && <ul className="plain-reasons">{reasons.map((r, i) => <li key={i}>{r}</li>)}</ul>}
        {next && <p className="plain-next">{link ? <Link href={link}>{next}</Link> : next}</p>}
        {children}
      </div>
    </section>
  );
}

/** «صبح بخیر» … by the hour in Tehran. */
export function greeting(now = new Date()): string {
  const h = Number(new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Tehran', hour: '2-digit', hourCycle: 'h23' }).format(now));
  return h < 5 ? 'شب بخیر' : h < 12 ? 'صبح بخیر' : h < 17 ? 'روز بخیر' : h < 21 ? 'عصر بخیر' : 'شب بخیر';
}
