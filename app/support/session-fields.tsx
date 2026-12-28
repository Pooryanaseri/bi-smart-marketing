'use client';
import Share from '../acquisition/hub/share';
import { useState, useEffect, useRef } from 'react';
import { questions } from '@/modules/support/start';
import type { Answers } from '@/modules/support/interview';
export function SessionFields({ previous, models }: { previous?: Answers; models: Record<string, string> }) {
  const [model, set] = useState<Answers['model']>(previous?.model ?? 'unknown');
  return (
    <>
      <label>
        مشتری چطور خرید می‌کند؟
        <select name="model" value={model} onChange={(e) => set(e.target.value as Answers['model'])}>
          {Object.entries(models).map(([v, t]) => (
            <option key={v} value={v}>
              {t}
            </option>
          ))}
        </select>
      </label>
      <label>
        {questions[model]}
        <input
          key={model}
          name="detail"
          maxLength={100}
          defaultValue={previous?.model === model ? previous.detail : ''}
        />
      </label>
    </>
  );
}
export function Queue({ action }: { action: () => Promise<void> }) {
  const fired = useRef(false);
  const [failed, fail] = useState(false);
  useEffect(() => {
    if (fired.current) return;
    fired.current = true;
    action().catch(() => fail(true));
  }, [action]);
  return failed ? <p role="status">واگذاری خودکار تأیید نشد. وضعیت کار را بررسی کن.</p> : null;
}
export function Copy({
  message,
  path,
  store,
  product,
}: {
  message: string;
  path: string | null;
  store: string;
  product: string;
}) {
  const [draft, edit] = useState(message);
  const [status, set] = useState('');
  return (
    <>
      <textarea
        aria-label="متن آماده برای ویرایش"
        value={draft}
        onChange={(e) => {
          edit(e.target.value);
          set('');
        }}
        rows={4}
        maxLength={480}
        style={{ width: '100%' }}
      />
      <button
        type="button"
        className="btn"
        onClick={async (e) => {
          const el = e.currentTarget.previousElementSibling as HTMLTextAreaElement;
          try {
            await navigator.clipboard.writeText(el.value);
            set('کپی شد');
          } catch {
            el.select();
            set('متن را کپی کن');
          }
        }}
      >
        کپی متن
      </button>
      <small role="status">{status}</small>
      <small>ویرایش فقط برای کپی و اشتراک است. متن صندوق تغییر نمی‌کند.</small>
      {path && <Share path={path} message={draft} card={{ store, title: product }} />}
    </>
  );
}
