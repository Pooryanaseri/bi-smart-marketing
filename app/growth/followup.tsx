'use client';
import { useState } from 'react';
import { barriers } from '@/lib/coaching.mjs';
import { sessionPrompt, type ReflectionLog } from '@/lib/growth-review';
import { faInt } from '@/lib/format';
import { Hidden, Submit } from './session';
import { saveGrowth } from './actions';
import css from './growth.module.css';
export function Followup({
  store,
  revision,
  prior,
  seen,
  due,
}: {
  store: string;
  revision: number;
  prior?: ReflectionLog;
  seen: string[];
  due: boolean;
}) {
  const [barrier, select] = useState('none'),
    [confidence, rate] = useState(prior?.confidence ?? 7);
  const [example, write] = useState('');
  return (
    <details open={due} className={css.entry}>
      <summary>جلسه کوتاه پیگیری با کیمیاگر</summary>
      <form action={saveGrowth} className={css.form}>
        <Hidden store={store} revision={revision} op="session" />
        {prior && (
          <p>
            قرار قبلی تو «{prior.next}» بود. با اطمینان {faInt(prior.confidence)} از ۱۰ شروع کردی. چه اتفاقی افتاد؟
          </p>
        )}
        <label>
          کجا کار بهتر پیش رفت؟ اگر هنوز شروع نکردی، چه چیزی شروع را ممکن می‌کند؟
          <textarea
            name="exception"
            required
            minLength={3}
            maxLength={240}
            value={example}
            onChange={(e) => write(e.target.value)}
          />
        </label>
        {example.trim().length >= 3 && (
          <>
            <label>
              مانع اصلی کدام بود؟
              <select name="barrier" value={barrier} onChange={(e) => select(e.target.value)}>
                {Object.entries(barriers).map(([k, [v]]) => (
                  <option value={k} key={k}>
                    {v}
                  </option>
                ))}
              </select>
            </label>
            <label>
              اطمینان به ادامه · {faInt(confidence)} از ۱۰
              <input
                type="range"
                min={1}
                max={10}
                value={confidence}
                name="confidence"
                onChange={(e) => rate(+e.target.value)}
              />
            </label>
            <label>
              <span aria-live="polite">{sessionPrompt(seen, barrier, confidence)}</span>
              <input name="next" placeholder="قدم بعدی و زمان انجام آن" required minLength={3} maxLength={240} />
            </label>
            <small>این قرار در دفتر خصوصی ذخیره می‌شود. تعداد کارهای انجام‌شده تغییر نمی‌کند.</small>
            <Submit label="ثبت قرار پیگیری" />
          </>
        )}
      </form>
    </details>
  );
}
