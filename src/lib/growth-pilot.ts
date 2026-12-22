import { identity } from './growth-outcome.ts';
import { plusDays } from './coaching.mjs';
import type { Journal } from '../modules/coaching';
import type { Option } from './growth-board';

export function pilotHistory(j: Pick<Journal, 'history' | 'outcomeHistory'>, today: string) {
  const trials = (j.outcomeHistory ?? j.history).filter(
    (a) =>
      a.closed <= today &&
      a.closed >= plusDays(today, -179) &&
      a.review.components?.some((r) => r.randomized),
  );
  const rows = trials
    .map((a) => {
      const r = a.review,
        c = r.components![0],
        v = c.interval;
      const invalid =
        r.components!.length !== 1 ||
        a.portfolio?.rows.length !== 1 ||
        a.portfolio.rows[0].key !== c.key ||
        !(a.target > 0 && a.done === a.target && c.complete) ||
        c.issue ||
        r.disrupted?.trim() ||
        r.campaign ||
        !a.started ||
        a.due !== plusDays(a.started, 6) ||
        a.closed <= a.due ||
        !c.data ||
        c.data.minutes !== r.actualMinutes ||
        c.data.cash !== r.extraCost ||
        !Number.isSafeInteger(c.net) ||
        !Number.isSafeInteger(c.minimum) ||
        !(c.minimum! > 0) ||
        !Number.isInteger(c.checked) ||
        !(c.checked! >= 30) ||
        !v ||
        v.length !== 2 ||
        !v.every(Number.isFinite) ||
        !(v[0] <= c.net! && c.net! <= v[1]) ||
        !Number.isFinite(a.minuteValue ?? 0) ||
        c.data.after -
          c.data.before -
          (c.data.control - c.data.prior) -
          c.data.cash -
          c.data.minutes * (a.minuteValue ?? 0) !==
          c.net;
      return {
        id: identity(c),
        title: c.title,
        start: a.started,
        due: a.due,
        state: invalid ? 'excluded' : v![1] < 0 ? 'loss' : v![0] > c.minimum! ? 'above' : 'uncertain',
      };
    })
    .sort((a, b) => b.due.localeCompare(a.due));
  const stopped = new Set<string>();
  for (const row of rows) {
    const recent = rows.filter((other) => other.id === row.id);
    if (recent[0] === row && row.state === 'loss' && recent[1]?.state === 'loss' && recent[1].due < row.start)
      stopped.add(row.id);
  }
  return {
    rows,
    refusal: (o: Option) =>
      stopped.has(identity(o))
        ? 'دو پایلوت جداگانه اخیر این روش نشانه زیان داشتند. فرض و اقدام را بازطراحی کن.'
        : '',
  };
}
