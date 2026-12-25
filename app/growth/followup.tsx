'use client';
import { useState } from 'react';
import { barriers, plusDays } from '@/lib/coaching.mjs';
import { sessionPrompt, checkDays, followupOutcomes, type ReflectionLog } from '@/lib/growth-review';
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
  today,
  draft,
  check,
  deadline,
}: {
  store: string;
  revision: number;
  prior?: ReflectionLog;
  seen: string[];
  due: boolean;
  today: string;
  draft?: string;
  check?: string;
  deadline: string;
}) {
  const [barrier, select] = useState('none'),
    [confidence, rate] = useState(prior?.confidence ?? 7);
  const [example, write] = useState('');
  const [previous, report] = useState('');
  return (
    <details id="pulse-follow" open={due} className={css.entry}>
      <summary>جلسه کوتاه پیگیری با کیمیاگر</summary>
      <form action={saveGrowth} className={css.form}>
        <Hidden store={store} revision={revision} op="session" />
        {prior && (
          <label>
            قرار قبلی تو «{prior.next}» بود. با اطمینان {faInt(prior.confidence)} از ۱۰ شروع کردی. چه اتفاقی
            افتاد؟
            <select required name="previous" value={previous} onChange={(e) => report(e.target.value)}>
              <option value="" disabled>
                نتیجه قرار قبلی را انتخاب کن
              </option>
              {Object.entries(followupOutcomes).map(([v, title]) => (
                <option key={v} value={v}>
                  {title}
                </option>
              ))}
            </select>
          </label>
        )}
        <label>
          {previous === 'done'
            ? 'چه چیزی در انجام این قرار به تو کمک کرد؟'
            : previous === 'part'
              ? 'کدام قسمت پیش رفت و کجا متوقف شدی؟'
              : previous === 'blocked'
                ? 'چه چیزی مانع شروع شد؟'
                : previous === 'waiting'
                  ? 'چه چیزی را تا موعد باید آماده کنی؟'
                  : 'کجا کار بهتر پیش رفت؟ اگر هنوز شروع نکردی، چه چیزی شروع را ممکن می‌کند؟'}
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
              مانع اصلی کدام بود؟ اگر روش کار روشن نیست «ابهام» و اگر آن را بلدی ولی برایت مهم نیست «اولویت یا
              انگیزه پایین» را انتخاب کن.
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
              <span aria-live="polite">{sessionPrompt(seen, barrier, confidence, previous)}</span>
              <input
                name="next"
                defaultValue={draft}
                placeholder="قدم بعدی و زمان انجام آن"
                required
                minLength={3}
                maxLength={240}
              />
            </label>
            {today <= deadline && (
              <label>
                چه وقت دوباره این قرار را بررسی کنیم؟
                <select name="checkDate" defaultValue={check}>
                  <option value="">هم‌زمان با مرور عادی برنامه</option>
                  {Object.entries(checkDays)
                    .filter(([k]) => plusDays(today, +k) <= deadline)
                    .map(([k, v]) => (
                      <option key={k} value={k}>
                        {v}
                      </option>
                    ))}
                </select>
              </label>
            )}
            <small>این قرار در دفتر خصوصی ذخیره می‌شود. تعداد کارهای انجام‌شده تغییر نمی‌کند.</small>
            <Submit label="ثبت قرار پیگیری" />
          </>
        )}
      </form>
    </details>
  );
}
