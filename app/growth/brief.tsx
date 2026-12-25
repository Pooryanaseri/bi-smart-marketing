import { PulseCard, type displayPulse } from './pulse';
import { arm } from '@/lib/growth-impact';
import { schedule } from '@/lib/growth-review';
import { FilterLink } from '../filter-link';
import { businessToday } from '@/lib/as-of';
import { faDate, faInt } from '@/lib/format';
import { tracks, nextStep } from '@/lib/coaching.mjs';
import type { Journal } from '@/modules/coaching';
import css from './growth.module.css';

export function GrowthBrief({
  journal,
  pulse,
}: {
  journal: Journal | null;
  pulse?: Awaited<ReturnType<typeof displayPulse>>;
}) {
  if (!journal) return null;
  const a = journal.active;
  const reminder = a ? schedule(a, businessToday()) : null;
  if (pulse)
    return (
      <PulseCard value={pulse} compact>
        {a && (
          <>
            <strong>{tracks[a.focus][0]}</strong>
            {a.experiment && <p>تقویم مقایسه امروز · {arm(a.experiment, businessToday())}</p>}
            <progress aria-label="پیشرفت برنامه" value={a.done} max={a.target} />
            <small>
              {faInt(a.done)} از {faInt(a.target)} {a.unit} · {reminder?.label}{' '}
              {reminder && faDate(reminder.date)}
            </small>
          </>
        )}
      </PulseCard>
    );
  return (
    <section className={css.card}>
      <div>
        <strong>مربی رشد {a ? ' · ' + tracks[a.focus][0] : ''}</strong>
        <p>
          {a?.experiment
            ? 'تقویم مقایسه امروز · ' + arm(a.experiment, businessToday())
            : nextStep(a, businessToday())}
        </p>
        {a && (
          <>
            <progress aria-label="پیشرفت برنامه" value={a.done} max={a.target} />
            <small>
              {faInt(a.done)} از {faInt(a.target)} {a.unit} · {reminder?.label}{' '}
              {reminder && faDate(reminder.date)}
            </small>
          </>
        )}
      </div>
      <FilterLink href="/growth" className="btn btn-primary">
        {a ? 'پیگیری برنامه' : 'شروع جلسه رشد'}
      </FilterLink>
    </section>
  );
}
