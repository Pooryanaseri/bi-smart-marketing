import Link from 'next/link';
import type { ReactNode } from 'react';
import { plain } from '@/lib/plain-words.mjs';

/**
 * One finding in four plain lines — data, analysis, action, value — so the owner understands it without help.
 * Pages lead with their findings; tables and method notes go under <Details>.
 */
export interface FindingProps {
  title: string;
  data: ReactNode;
  analysis: ReactNode;
  action: ReactNode;
  value?: ReactNode;
  tone?: 'good' | 'warn' | 'bad';
  link?: string;
  children?: ReactNode;     // the owner's buttons, when the action is theirs
}

export function Finding({ title, data, analysis, action, value, tone, link, children }: FindingProps) {
  return (
    <li className={`card finding${tone ? ` finding-${tone}` : ''}`}><div className="card-body">
      <strong>{plain(title)}</strong>
      <dl className="cycle-steps">
        <dt>داده</dt><dd>{plain(data)}</dd>
        <dt>تحلیل</dt><dd>{plain(analysis)}{link && <> <Link href={link} className="muted">جزئیات</Link></>}</dd>
        <dt>اقدام</dt><dd><b>{plain(action)}</b></dd>
        {value != null && <><dt>ارزش</dt><dd>{plain(value)}</dd></>}
      </dl>
      {children && <div style={{ marginBlockStart: 10 }}>{children}</div>}
    </div></li>
  );
}

/** A page's findings; when there are none, one calm line instead of an empty block. */
export function Findings({ id, title = 'یافته‌ها', empty, children }: { id: string; title?: string; empty: string; children: ReactNode[] }) {
  const items = children.filter(Boolean);
  return (
    <section className="section" aria-labelledby={id}>
      <div className="section-head"><h2 id={id}>{title}</h2></div>
      {items.length === 0 ? <p className="notice">{empty}</p> : <ol className="today-list">{items}</ol>}
    </section>
  );
}

/** An analysis section, folded: its title and count stay visible, the tables and method one click away. */
export function Details({ id, title, extra, children, open }: { id?: string; title: ReactNode; extra?: ReactNode; children: ReactNode; open?: boolean }) {
  return (
    <details className="details-block" open={open}>
      <summary><h2 id={id} className="details-title">{title}</h2>{extra && <span className="muted"> {extra}</span>}</summary>
      <div className="details-body">{children}</div>
    </details>
  );
}
