'use client';
// The owner's goal figure, checked against the store's own history while it is typed (lib/goal-realism.mjs):
// below the usual trend, realistic, a stretch seen before, or beyond anything the store has done. Advice, not a lock:
// the owner still decides.
import { useState } from 'react';
import { judgeTarget } from '@/lib/goal-realism.mjs';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

const parse = (s: string) => Number(s.replace(FA_DIGITS, latinDigit).replace(/[٬,\s]/g, ''));

export function GoalTargetInput({ label, defaultValue, baseline, proposed, windows }: {
  label: string; defaultValue: string; baseline: number; proposed: number | null;
  windows: { count: number; median: number | null; best: number | null };
}) {
  const [v, setV] = useState(defaultValue);
  const j = judgeTarget(parse(v), { baseline, proposed }, windows);
  return (
    <>
      <label>{label}
        <input name="target" inputMode="numeric" dir="ltr" required style={{ inlineSize: 150 }} value={v}
          onChange={(e) => setV(e.target.value)} aria-describedby="goal-fit" />
      </label>
      <p id="goal-fit" className={`goal-fit ${j?.tone ?? ''}`} aria-live="polite" style={{ margin: 0, flexBasis: '100%' }}>
        {j ? <><strong>{j.title}:</strong> {j.detail}</> : null}
      </p>
    </>
  );
}
