import type { PoolClient } from 'pg';
import type { PortfolioStore } from '@/modules/support/portfolio';
import { feedback, phases, type Phase } from '@/modules/support/discovery';
import { faInt } from '@/lib/format';
type Check = {
  seller_id: string;
  author: string;
  score: number;
  previous: number | null;
  phase: Phase;
  flags: number;
};
export async function checks(db: PoolClient) {
  if (!(await db.query("select to_regclass('public.discovery_checks') ok")).rows[0].ok) return [];
  return (
    await db.query<Check>(`with latest as (select distinct on(seller_id,author) * from public.discovery_checks order by seller_id,author,saved desc,id desc)
 select l.seller_id,l.author,l.score,l.phase,l.flags, (select c.score from public.discovery_checks c where c.seller_id=l.seller_id and c.author=l.author and c.phase='completed' and c.meeting_id is distinct from l.meeting_id and c.saved<l.saved order by c.saved desc limit 1) as previous from latest l order by l.score,l.saved`)
  ).rows;
}
export function Supervision({ stores, rows }: { stores: PortfolioStore[]; rows: Check[] }) {
  const list = rows.flatMap((row) => {
    const store = stores.find((s) => s.id === row.seller_id);
    const agent = store?.agents.find((a) => a.id === row.author);
    return store && agent ? [{ ...row, store, agent }] : [];
  });
  if (!list.length) return null;
  const attention = list.filter(
    (row) => row.score < 75 || ['check', 'incomplete', 'draft'].includes(row.phase),
  );
  const flagged = new Set(attention);
  const ordered = [...attention, ...list.filter((r) => !flagged.has(r))];
  return (
    <details className="card">
      <summary>کیفیت جلسه‌های شروع · {faInt(attention.length)} مورد برای بازبینی</summary>
      <p>
        آخرین وضعیت هر پشتیبان در هر فروشگاه. امتیاز کیفیت ثبت و تصمیم‌گیری است. پیش‌نویس جزو جلسه‌های
        تکمیل‌شده نیست.
      </p>
      {ordered.map((r) => (
        <details key={r.seller_id + r.author}>
          <summary>
            {flagged.has(r) && 'بازبینی · '}
            {r.agent.name} · {r.store.name} · {phases[r.phase]} · {faInt(r.score)} از ۱۰۰
          </summary>
          {r.previous !== null && <p>امتیاز جلسه تکمیل‌شده قبلی · {faInt(r.previous)}</p>}
          {feedback(r.flags).map((note) => (
            <p key={note}>{note}</p>
          ))}
          {!r.flags && <p>در مرور بعد، شاهد اجرای توافق و نتیجه را با پشتیبان بررسی کن.</p>}
        </details>
      ))}
    </details>
  );
}
