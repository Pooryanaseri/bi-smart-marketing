import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import type { MoneyOnTable } from '@/modules/money';
import { winbackAction } from './actions';

/** «پول خوابیده»: one big number, where it is, and the one tap that goes after each part. */
export function MoneyCard({ m }: { m: MoneyOnTable }) {
  if (m.items.length === 0) return null;
  return (
    <section className="card money-card" aria-labelledby="money-h">
      <div className="card-body">
        <div className="money-head">
          <h2 id="money-h">پول خوابیده فروشگاه شما</h2>
          <div className="money-total">{toman(m.total)}</div>
          <p className="muted" style={{ margin: 0 }}>همین حالا، از داده‌های خود فروشگاه. هر بخش یک قدم برای برگرداندن دارد.</p>
        </div>
        <ul className="money-list">
          {m.items.map((i) => (
            <li key={i.key}>
              <div className="money-row"><strong>{i.title}</strong><span className="money-amount">{toman(i.amount)}</span></div>
              <p className="muted" style={{ margin: '2px 0 6px' }}>{i.why}</p>
              {i.cta.action === 'winback'
                ? <form action={winbackAction}><button type="submit" className="btn btn-primary">{i.cta.label}</button></form>
                : <Link href={i.cta.href!} className="btn">{i.cta.label}</Link>}
            </li>
          ))}
        </ul>
        <p className="money-back">
          {m.returned.measured > 0
            ? m.returned.amount > 0
              ? <>در ۹۰ روز اخیر، اقدام‌هایی که تأیید کردید <b>{toman(m.returned.amount)}</b> سود اضافه برگرداندند (در مقایسه با گروه کنترل، یعنی فقط آنچه بدون اقدام نمی‌آمد).</>
              : <>اقدام‌های ۹۰ روز اخیر هنوز سود اضافه‌ای در مقایسه با گروه کنترل نشان نداده‌اند. <Link href="/uplift#score-h">کارنامه سود</Link></>
            : 'هنوز اقدامی به پایان سنجش نرسیده است؛ بعد از اولین کمپین تأییدشده، اینجا می‌بینید چقدرش برگشت.'}
        </p>
      </div>
    </section>
  );
}
