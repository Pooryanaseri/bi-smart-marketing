'use client';
import { Choice } from './choice';
import Share from '../acquisition/hub/share';
import { Children, useState, useEffect, useRef } from 'react';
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

import { aims, feedback, quality, signature } from '@/modules/support/discovery';
import { interview } from '@/modules/support/intake';
import { priorities, probes, causes, why, proofs, methods, readiness } from '@/modules/support/cycle';
function options(items: Record<string, string>) {
  return Object.entries(items).map(([v, t]) => (
    <option key={v} value={v}>
      {t}
    </option>
  ));
}
export function Discovery({ a, topics, barriers }: { a?: Answers; topics: string[]; barriers: string[] }) {
  const [priority, setPriority] = useState(a?.priority ?? 'unknown');
  const [cause, setCause] = useState(a?.cause ?? 'unknown');
  return (
    <>
      <label>
        اگر در سه ماه آینده فقط یک مشکل حل شود، کدام باشد؟
        <Choice name="concern" value={a?.concern} items={[...topics, ...Object.values(priorities)]} />
      </label>
      <label>
        چه نتیجه‌ای همکاری را برای شما ارزشمند می‌کند؟
        <Choice
          name="outcome"
          value={a?.outcome}
          items={[
            'افزایش مراجعه',
            'افزایش تبدیل به خرید',
            'خرید مجدد بیشتر',
            'افزایش درآمد',
            'بهبود سود',
            'کاهش موجودی راکد',
            'وصول منظم‌تر',
          ]}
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
      <div className={priority !== 'unknown' ? 'intake-section' : 'standard-intake intake-section'}>
        <label>
          {probes[priority]}
          <Choice
            key={priority}
            name="example"
            value={priority === a?.priority ? a.example : ''}
            items={[
              ...barriers,
              'افت مکرر فروش',
              'افت تعداد خریدار',
              'درخواست تکراری کالای ناموجود',
              'خرید مجدد کمتر',
            ]}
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
            <Choice
              name="reason"
              value={cause === a?.cause && priority === a.priority ? a.reason : ''}
              items={[
                ...barriers,
                'کمبود آموزش',
                'پیگیری نامنظم',
                'گزینه نامتناسب با بودجه',
                'ثبت ناقص اطلاعات',
              ]}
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
        <details open={cause !== 'unknown'}>
          <summary>یک توضیح دیگر را هم امتحان کن</summary>
          <label>
            اگر علت اول درست نباشد، احتمال دیگر چیست؟
            <select name="alternative" defaultValue={a?.alternative}>
              {options(causes)}
            </select>
          </label>
          <label>
            کدام شاهد بین این دو فرق می‌گذارد؟
            <Choice
              name="distinction"
              value={a?.distinction}
              items={[
                'مقایسه دو شیفت مشابه',
                'بررسی دلیل انصراف چند متقاضی',
                'مقایسه دو پیشنهاد با بودجه متفاوت',
                'بررسی سوابق فروش',
              ]}
            />
          </label>
        </details>
        <small>
          اگر مطمئن نیستید علت را باز بگذارید. تا رسیدن به یک عامل قابل تغییر بپرسید چرا و یک نمونه واقعی را
          بررسی کنید.
        </small>
      </div>
    </>
  );
}
export function Agreement({ a, solo, suggested }: { a?: Answers; solo: boolean; suggested: string }) {
  return (
    <>
      <label>
        چه نشانه‌ای را بررسی می‌کنید؟
        <select name="aim" defaultValue={a?.aim}>
          {options(aims)}
        </select>
      </label>
      <label>
        مسئول اقدام
        <Choice
          name="responsible"
          value={a?.responsible || (solo ? 'مالک' : '')}
          items={['مالک', 'مربی', 'صندوق‌دار', 'فروشنده', 'مسئول شیفت']}
        />
      </label>
      <label>
        وقت، موجودی، مهارت و دسترسی بررسی شد؟
        <select name="readiness" defaultValue={a?.readiness}>
          {options(readiness)}
        </select>
      </label>
      <label>
        کدام راه را با مالک انتخاب کردید؟
        <select name="action" defaultValue={suggested}>
          {options(methods)}
        </select>
      </label>
      <label>
        اگر روش قبلاً جواب نداده چه چیزی عوض شده؟
        <Choice
          name="changed"
          value={a?.changed}
          items={['تغییر زمان', 'تغییر گروه مشتری', 'تغییر روش معرفی', 'تغییر محصول پیشنهادی']}
        />
      </label>
      <label>
        چه زمانی روش را عوض می‌کنیم و جایگزین چیست؟
        <Choice
          name="test"
          value={a?.test}
          items={[
            'مقایسه نتیجه با هفته پیش',
            'آزمون در دو شیفت مشابه',
            'ثبت علت انصراف و مقایسه خرید',
            'مرور موجودی و فروش در پایان هفته',
          ]}
        />
      </label>
      <label>
        چند روز دیگر نتیجه را مرور کنیم؟
        <input
          name="reviewDays"
          inputMode="numeric"
          maxLength={2}
          defaultValue={a?.explicitReview ? a.reviewDays : ''}
          placeholder="۱ تا ۲۸ روز"
        />
      </label>
    </>
  );
}
const guide = [
  [
    'دغدغه مالک',
    'اگر فقط یک چیز در سه ماه آینده بهتر شود، دوست داری چه باشد؟',
    'یک تغییر قابل مشاهده',
    'کدام مشکل تکرار شده یا پیامد جدی داشته است؟',
    'عبارت کلی مثل فروش بهتر',
  ],
  [
    'مشتری و محصول',
    'مشتری از بین چند فروشنده چرا شما را انتخاب کرد؟',
    'نیاز واقعی و تفاوت پیشنهاد',
    'کدام دلیل در چند مراجعه تکرار شده است؟',
    'حدس فروشنده به جای نظر مشتری',
  ],
  [
    'شواهد',
    'از روی دفتر یا صندوق یک روز عادی را ببینیم؟',
    'مقایسه دو روز شبیه هم و یک علت رقیب',
    'چه چیزی نظر ما را عوض می‌کند؟',
    'مقایسه دو کانال متفاوت یا صفر به جای نامشخص',
  ],
  [
    'اقتصاد و ظرفیت',
    'اگر سفارش فردا دو برابر شود کجا گیر می‌کنید؟',
    'زمان وصول، موجودی و توان تحویل',
    'در آخرین معامله چقدر و چه وقت پول برگشت؟',
    'یکی دانستن فروش با پول نقد یا سود',
  ],
  [
    'انتخاب اقدام',
    'کدام یک کار با امکانات فعلی شدنی است؟',
    'یک مسئول و یک نشانه قابل ثبت',
    'اگر نتیجه نگرفتیم چه تغییری بدهیم؟',
    'اقدام نامرتبط یا موعد نامعلوم',
  ],
  [
    'توافق نهایی',
    'برداشتم را برایتان می‌خوانم، کدام قسمت را تغییر دهیم؟',
    'توافق روشن مالک و مسئول',
    'چه روزی با چه مدرکی نتیجه را مرور کنیم؟',
    'تأیید قبلی پس از تغییر توافق',
  ],
];
export function Intake({
  initial,
  children,
  canLaunch,
}: {
  initial: string;
  children: React.ReactNode;
  canLaunch: boolean;
}) {
  const [step, go] = useState(0),
    [level, setLevel] = useState(initial),
    [a, set] = useState<Answers>(),
    [error, fail] = useState(''),
    [seal, sign] = useState('');
  const ref = useRef<HTMLDivElement>(null);
  function read() {
    const f = ref.current?.closest('form');
    if (!f) return;
    try {
      const data = new FormData(f);
      data.set('version', '95');
      set(interview(data));
      fail('');
    } catch (e) {
      set(undefined);
      fail((e as Error).message);
    }
  }
  useEffect(() => {
    read();
  }, [step, level]);
  function move(i: number) {
    read();
    go(i);
    ref.current?.scrollIntoView({ block: 'start' });
  }
  const q = a ? quality(a) : null,
    notes = q ? feedback(q.flags & ~(1 << 11)) : [];
  const ready = q && ['ready', 'completed'].includes(q.phase) && !error;
  const [title, how, goal, ask, avoid] = guide[step];
  return (
    <div
      ref={ref}
      className="intake stack-form"
      style={{ scrollMarginTop: 100 }}
      data-level={level}
      onChange={(e) => {
        const key = (e.target as HTMLInputElement).name;
        if (key !== 'confirmed' && key !== 'auto') sign('');
        queueMicrotask(read);
      }}
      onKeyDown={(e) => {
        if (e.key === 'Enter' && (e.target as HTMLElement).tagName === 'INPUT') e.preventDefault();
      }}
    >
      <strong>
        مرحله {(step + 1).toLocaleString('fa-IR')} از ۶ · {title}
      </strong>
      <progress max={6} value={step + 1} style={{ width: '100%' }} />
      <div style={{ display: step === 0 ? 'grid' : 'none' }}>
        <label>
          نوع جلسه
          <select name="depth" value={level} onChange={(e) => setLevel(e.target.value)}>
            <option value="quick">شروع سریع · بدون سابقه یا وقت محدود</option>
            <option value="standard">شناخت استاندارد</option>
            <option value="deep">بررسی عمیق و شعبه‌ها</option>
          </select>
        </label>
        <small>پاسخ‌ها با تغییر سطح باقی می‌مانند. اطلاعات شخصی مشتری را وارد نکنید.</small>
      </div>
      <details key={step}>
        <summary>راهنمای گفت‌وگو</summary>
        <p>{how}</p>
        <p>دنبال این باش · {goal}</p>
        <p>اگر مبهم بود · {ask}</p>
        <p>نپذیر · {avoid}</p>
      </details>
      {Children.toArray(children).map((child, i) => (
        <div key={i} style={{ display: step === i ? 'grid' : 'none' }}>
          {child}
        </div>
      ))}
      {error && <p role="alert">{error}</p>}
      {a && q && step >= 4 && (
        <>
          <p>راه‌های سازگار با دغدغه · {q.options.map((k) => methods[k]).join('، ')}</p>
          {notes.length > 0 && <small>{ready ? 'برای بهبود جلسه' : 'موارد قابل بررسی'}</small>}
          {notes.length > 0 && (
            <ul role="status">
              {notes.map((t) => (
                <li key={t}>{t}</li>
              ))}
            </ul>
          )}
          {step === 5 && (
            <>
              <strong>با مالک مرور کنید</strong>
              <p>
                {a.concern} · {a.outcome}
              </p>
              <p>
                {a.product} · {a.branchScope || 'کل فروشگاه'} · {methods[a.action]} · {aims[a.aim]}
              </p>
              <p>
                مسئول · {a.responsible} · روش ثبت · {a.source} · مرور پس از{' '}
                {a.reviewDays.toLocaleString('fa-IR')} روز
              </p>
              <p>{a.test}</p>
              {ready ? (
                <>
                  <label>
                    <input
                      type="checkbox"
                      name="confirmed"
                      value="yes"
                      checked={!!seal}
                      onChange={(e) => sign(e.target.checked ? signature(new FormData(e.target.form!)) : '')}
                    />
                    مالک همین جمع‌بندی را تأیید کرد.
                  </label>
                  <input type="hidden" name="seal" value={seal} />
                  {seal &&
                    ['capture', 'basket', 'offer', 'source', 'stock', 'booking'].includes(a.action) && (
                      <label>
                        <input type="checkbox" name="auto" value="yes" />
                        با اجازه مالک، واگذاری خودکار همین کار به صندوق
                      </label>
                    )}
                  {seal && (
                    <>
                      <button className="btn btn-primary" type="submit" name="intent" value="final">
                        ثبت توافق بدون تغییر هدف مالی
                      </button>
                      {canLaunch && level !== 'quick' && (
                        <button className="btn" type="submit" name="start" value="yes">
                          ثبت توافق و فعال‌سازی هدف آزمایشی
                        </button>
                      )}
                    </>
                  )}
                </>
              ) : (
                <p>هنوز برای توافق آماده نیست. موارد بالا را مرور کن یا پیش‌نویس ذخیره کن.</p>
              )}
            </>
          )}
        </>
      )}
      <div className="inline-form">
        {step > 0 && (
          <button type="button" className="btn" onClick={() => move(step - 1)}>
            قبلی
          </button>
        )}
        {step < 5 && (
          <button type="button" className="btn btn-primary" onClick={() => move(step + 1)}>
            ادامه
          </button>
        )}
      </div>
      <button type="submit" name="intent" value="draft" className="btn">
        ذخیره پیش‌نویس
      </button>
    </div>
  );
}
