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

import { priorities, probes, causes, why, proofs, methods, readiness } from '@/modules/support/cycle';
function options(items: Record<string, string>) {
  return Object.entries(items).map(([v, t]) => (
    <option key={v} value={v}>
      {t}
    </option>
  ));
}
export function Discovery({ a }: { a?: Answers }) {
  const [priority, setPriority] = useState(a?.priority ?? 'unknown');
  const [cause, setCause] = useState(a?.cause ?? 'unknown');
  return (
    <>
      <label>
        اگر در سه ماه آینده فقط یک مشکل حل شود، کدام باشد؟
        <input
          name="concern"
          maxLength={100}
          defaultValue={a?.concern}
          placeholder="با کلمات خود مالک، بدون مشخصات مشتری"
        />
      </label>
      <label>
        چه نتیجه‌ای همکاری را برای شما ارزشمند می‌کند؟
        <input
          name="outcome"
          maxLength={100}
          defaultValue={a?.outcome}
          placeholder="مثلاً متقاضی جدی از دست نرود"
        />
      </label>
      <label>
        موضوع اصلی نگرانی
        <select
          name="priority"
          value={priority}
          onChange={(e) => {
            setPriority(e.target.value as typeof priority);
            setCause('unknown');
          }}
        >
          {options(priorities)}
        </select>
      </label>
      <div
        className={
          ['cash', 'team', 'convert'].includes(priority) ? 'intake-section' : 'standard-intake intake-section'
        }
      >
        <label>
          {probes[priority]}
          <input
            key={priority}
            name="example"
            maxLength={100}
            defaultValue={priority === a?.priority ? a.example : ''}
          />
        </label>
        <label>
          علت احتمالی به نظر شما چیست؟
          <select name="cause" value={cause} onChange={(e) => setCause(e.target.value as typeof cause)}>
            {options(causes)}
          </select>
        </label>
        <div key={priority + cause}>
          <label>
            {why[cause]}
            <input
              name="reason"
              maxLength={100}
              defaultValue={cause === a?.cause && priority === a.priority ? a.reason : ''}
            />
          </label>
          <label>
            چه شاهدی داریم؟
            <select
              name="proof"
              defaultValue={cause === a?.cause && priority === a.priority ? a.proof : 'guess'}
            >
              {options(proofs)}
            </select>
          </label>
        </div>
        <small>
          اگر مطمئن نیستید علت را باز بگذارید. تا رسیدن به یک عامل قابل تغییر بپرسید چرا و یک نمونه واقعی را
          بررسی کنید.
        </small>
      </div>
    </>
  );
}
export function Agreement({ a, solo, suggested }: { a?: Answers; solo: boolean; suggested: string }) {
  const [action, choose] = useState(Object.hasOwn(methods, suggested) ? suggested : 'none');
  const [confirmed, confirm] = useState(false);
  const [ready, setReady] = useState('unknown');
  return (
    <>
      <label>
        مسئول اقدام
        <input name="responsible" maxLength={100} defaultValue={solo ? 'مالک' : a?.responsible} />
      </label>
      <label>
        وقت، موجودی، مهارت و دسترسی بررسی شد؟
        <select
          name="readiness"
          value={ready}
          onChange={(e) => {
            setReady(e.target.value);
            confirm(false);
          }}
        >
          {options(readiness)}
        </select>
      </label>
      <label>
        کدام راه را با مالک انتخاب کردید؟
        <select
          name="action"
          value={action}
          onChange={(e) => {
            choose(e.target.value);
            confirm(false);
          }}
        >
          {options(methods)}
        </select>
      </label>
      <label>
        اگر روش متفاوت یا قبلاً ناموفق است، چرا و چه تغییری می‌دهیم؟
        <input name="changed" maxLength={100} />
      </label>
      <label>
        چه زمانی روش را عوض می‌کنیم و جایگزین چیست؟
        <input name="test" maxLength={100} placeholder="مثلاً اگر کسی پاسخ نداد، کانال معرفی را عوض کنیم" />
      </label>
      <label>
        چند روز دیگر نتیجه را مرور کنیم؟
        <input
          name="reviewDays"
          inputMode="numeric"
          maxLength={2}
          placeholder="۱ تا ۲۸ روز، پیش‌فرض ۷ یا برای خرید زمان‌بر ۱۴"
        />
      </label>
      {ready === 'ready' && action !== 'none' ? (
        <>
          <label>
            <input
              name="confirmed"
              type="checkbox"
              value="yes"
              checked={confirmed}
              onChange={(e) => confirm(e.target.checked)}
            />
            مالک با اقدام، مسئول، نتیجه مورد انتظار و زمان مرور موافقت کرد.
          </label>
          {confirmed && ['capture', 'basket', 'offer', 'source', 'stock', 'booking'].includes(action) && (
            <label>
              <input name="auto" type="checkbox" value="yes" />
              با اجازه مالک، همین اقدام ساده در صورت امکان خودکار به {solo ? 'مالک در صندوق' : 'صندوق'} واگذار
              شود.
            </label>
          )}
        </>
      ) : (
        <small>می‌توانی جلسه را ذخیره کنی و بعد از دیدن پیشنهاد، توافق را تکمیل کنی.</small>
      )}
    </>
  );
}

export function Intake({ initial, children }: { initial?: string; children: React.ReactNode }) {
  const [level, setLevel] = useState(initial || 'standard');
  return (
    <div className="intake stack-form" data-level={level}>
      <label>
        نوع جلسه
        <select name="depth" value={level} onChange={(e) => setLevel(e.target.value)}>
          <option value="quick">شروع سریع · بدون سابقه یا وقت محدود</option>
          <option value="standard">شناخت استاندارد · وضعیت معمول</option>
          <option value="deep">بررسی عمیق · چند شعبه یا مشکل پیچیده</option>
        </select>
      </label>
      <small>
        {level === 'quick'
          ? 'دغدغه، روش ثبت و اولین کار را مشخص کنید. اعداد و هدف مالی لازم نیست.'
          : level === 'deep'
            ? 'تفاوت شعبه‌ها، هزینه، شواهد و ظرفیت را با هم مرور کنید.'
            : 'یک نمونه واقعی و محدودیت اجرا را بررسی کنید.'}{' '}
        با تغییر سطح، پاسخ‌های قبلی حفظ می‌شوند.
      </small>
      {children}
    </div>
  );
}
