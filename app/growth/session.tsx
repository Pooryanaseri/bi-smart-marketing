'use client';
import { toLatinDigits } from '@/lib/digits.mjs';
import { useState } from 'react';
import { useFormStatus } from 'react-dom';
import Link from 'next/link';
import { tracks, barriers, periods, plusDays } from '@/lib/coaching.mjs';
import { faDate, faInt } from '@/lib/format';
import { metrics, observed, counters, type Finding } from '@/lib/growth-guidance';
import type { Snapshot } from '@/modules/coaching';
import { saveGrowth } from './actions';
import css from './growth.module.css';

export function Submit({ label }: { label: string }) {
  const { pending } = useFormStatus();
  return (
    <button className="btn btn-primary" type="submit" disabled={pending}>
      {pending ? 'در حال ثبت…' : label}
    </button>
  );
}
export function Hidden({ store, revision, op }: { store: string; revision: number; op: string }) {
  return (
    <>
      <input type="hidden" name="store" value={store} />
      <input type="hidden" name="revision" value={revision} />
      <input type="hidden" name="op" value={op} />
    </>
  );
}
const alternatives: Record<string, string> = {
  records: 'مبلغ و تخفیف یک فاکتور را با نسخه کاغذی کنترل می‌کنم',
  orders: 'در تماس با خریدار قبلی درباره تجربه خریدش می‌پرسم',
  basket: 'به‌جای تخفیف، یک ترکیب کاربردی از دو کالا پیشنهاد می‌دهم',
  margin: 'بهای خرید ثبت‌شده روی فاکتورها را با آخرین خرید تطبیق می‌دهم',
  stock: 'برای کالای ناموجود، یک جایگزین قابل‌قبول را با مشتری بررسی می‌کنم',
  market: 'پاسخ مشتریان تازه به دو روش معرفی فروشگاه را ثبت می‌کنم',
  team: 'یک تمرین پاسخ به اعتراض مشتری را با همکارم اجرا می‌کنم',
  strategy: 'درباره یک نیاز تازه با مشتری بالقوه گفت‌وگو می‌کنم',
};
type Props = {
  store: string;
  revision: number;
  today: string;
  choice: string;
  findings: Finding[];
  suggestions: { key: string; focus: string; title: string; href: string; basis: string }[];
  snapshot: Snapshot;
  limit: number;
  tip: string;
  why: string;
  minutes?: number;
  prior?: { action: string; unit: string; target: number; focus: string };
};
export function Session(p: Props) {
  const [step, set] = useState(0);
  const [focus, choose] = useState(p.choice);
  const [period, change] = useState('week');
  const [confidence, rate] = useState(7);
  const [pace, paceChange] = useState(p.limit);
  const [metric, measure] = useState('');
  const [counter, trackWith] = useState('');
  const [depth, expand] = useState(1);
  const event = counters[counter];
  const options = Object.entries(counters).filter(([, v]) => v[0] === focus);
  const related = p.findings.filter((f) => f.focus === focus);
  const track = tracks[focus];
  const same = p.prior?.focus === focus ? p.prior : null;
  const defaultAction =
    focus === 'stock' && related[0]?.href === '/pricing'
      ? 'دلیل فروش نرفتن یک کالای راکد را با بررسی تقاضا و قیمت می‌سنجم'
      : track[1];
  const due = plusDays(p.today, periods[period][1] - 1);
  const days = periods[period][1];
  const suggestion = Math.min(10000, pace * days);
  const [raw, setRaw] = useState(String(same?.target ?? suggestion));
  const goal = Number(toLatinDigits(raw));
  const updateGoal = (n: number) => setRaw(String(n));
  const valid = /^\d+$/.test(toLatinDigits(raw)) && goal >= 1 && goal <= 10000;
  const [problem, selectProblem] = useState('time');
  const titles = ['هدف', 'وضعیت', 'راه‌ها', 'تعهد'];
  return (
    <form
      className={css.form}
      action={saveGrowth}
      onKeyDown={(e) => {
        if (step < 3 && e.key === 'Enter' && e.target instanceof HTMLInputElement) e.preventDefault();
      }}
    >
      <Hidden {...p} op="start" />
      <div className={css.steps} aria-live="polite">
        {titles.map((name, i) => (
          <span key={name} aria-current={i === step ? 'step' : undefined}>
            {name}
          </span>
        ))}
      </div>
      <div hidden={step !== 0}>
        <div className={css.group}>
          <label>
            این دوره روی چه چیزی تمرکز می‌کنی؟
            <select
              name="focus"
              value={focus}
              onChange={(e) => {
                choose(e.target.value);
                trackWith('');
                updateGoal(suggestion);
              }}
            >
              {Object.entries(tracks).map(([k, t]) => (
                <option key={k} value={k}>
                  {t[0]}
                  {k === p.choice ? ' · پیشنهاد مربی' : ''}
                </option>
              ))}
            </select>
          </label>
          <label>
            چه تغییری انتظار داری و با چه عددی آن را می‌سنجی؟
            <input
              name="expect"
              required
              maxLength={180}
              minLength={3}
              placeholder="مثلاً افزایش متوسط مبلغ فاکتور از ۴۰۰ به ۴۵۰ هزار تومان"
            />
          </label>
          <label>
            سنجش نتیجه با داده‌های ۷ روز اخیر
            <select name="metric" value={metric} onChange={(e) => measure(e.target.value)}>
              <option value="">ارزیابی خودم</option>
              {Object.entries(metrics).map(([k, v]) => (
                <option key={k} value={k}>
                  {v}
                </option>
              ))}
            </select>
          </label>
          {metric && (
            <label>
              حداقل مقدار مطلوب در زمان مرور · فعلی{' '}
              {observed(p.snapshot, metric) == null ? 'نامشخص' : faInt(observed(p.snapshot, metric))}
              <input
                key={metric}
                name="threshold"
                required
                inputMode="numeric"
                pattern="[0-9۰-۹٠-٩٬,]+"
                onInput={(e) => {
                  const f = e.currentTarget;
                  const v = Number(toLatinDigits(f.value.replace(/[٬,]/g, '')));
                  f.setCustomValidity(
                    Number.isInteger(v) && v > 0 && v <= 1e14
                      ? ''
                      : 'حد مطلوب باید یک عدد صحیح مثبت تا صد هزار میلیارد باشد.',
                  );
                }}
                maxLength={20}
              />
              <small>
                این عدد با تعداد دفعات اجرای اقدام فرق دارد. برای مقایسه دو هفته مستقل دست‌کم ۷ روز فاصله لازم است.
              </small>
            </label>
          )}
          <label>
            زمان مرور نتیجه
            <select
              value={period}
              name="period"
              onChange={(e) => {
                change(e.target.value);
                updateGoal(pace * periods[e.target.value][1]);
              }}
            >
              {Object.entries(periods).map(([k, [v, n]]) => (
                <option key={k} value={k}>
                  {v} · {faDate(plusDays(p.today, n - 1))}
                </option>
              ))}
            </select>
          </label>
        </div>
      </div>
      <div hidden={step !== 1}>
        <div className={css.group}>
          {related.length ? (
            related.slice(0, 3).map((f, i) => (
              <div key={i} className={css.tile}>
                <b>{f.source}</b> · {f.value}
                <br />
                {f.question}{' '}
                <Link href={f.href} target="_blank" rel="noopener">
                  شواهد ↗
                </Link>
              </div>
            ))
          ) : (
            <p>{p.why}</p>
          )}
          <label>
            {related.length ? 'کدام نشانه با تجربه تو سازگار است و چرا؟' : track[4]}
            <textarea
              name="reality"
              required
              minLength={3}
              maxLength={300}
              placeholder="چه اتفاقی در فروشگاه افتاد؟ اگر مطمئن نیستی، بنویس چه چیزی را باید بررسی کنی."
            />
          </label>
          <details>
            <summary>ریشه‌یابی با پرسش «چرا؟»</summary>
            <div className={css.group}>
              <small>
                از یک اتفاق مشخص شروع کن. فقط تا جایی ادامه بده که شاهد داری. لازم نیست حتماً پنج پاسخ بنویسی.
              </small>
              {Array.from({ length: depth }, (_, i) => (
                <label key={i}>
                  {faInt(i + 1)} · {i ? 'چرا مورد قبلی اتفاق افتاد؟' : 'چرا فکر می‌کنی این اتفاق افتاد؟'}
                  <input name={'why' + i} maxLength={150} />
                </label>
              ))}
              {depth < 5 && (
                <button type="button" className="btn" onClick={() => expand(depth + 1)}>
                  یک چرا بیشتر
                </button>
              )}
              <label>
                کدام مانع را می‌توانی تغییر بدهی؟
                <input
                  name="hypothesis"
                  maxLength={200}
                  placeholder="مثلاً فروشنده هنگام شلوغی پیشنهاد مکمل نمی‌دهد"
                />
              </label>
              <label>
                چه مشاهده‌ای نشان می‌دهد این برداشت اشتباه است؟
                <input
                  name="disproof"
                  maxLength={200}
                  placeholder="مثلاً پیشنهادها ثبت می‌شوند ولی مشتری نمی‌پذیرد"
                />
              </label>
            </div>
          </details>
          <p className={css.tip}>{p.tip}</p>
        </div>
      </div>
      <div hidden={step !== 2}>
        <div className={css.group}>
          {options.length > 0 && (
            <label>
              روش پیگیری
              <select name="counter" value={counter} onChange={(e) => trackWith(e.target.value)}>
                <option value="">ثبت دستی اقدام دلخواه</option>
                {options.map(([k, v]) => (
                  <option key={k} value={k}>
                    خودکار · {v[1]}
                  </option>
                ))}
              </select>
              {event && (
                <small>
                  از لحظه شروع تا پایان موعد، هر رکورد مرتبط شمرده می‌شود. این شمارش به‌تنهایی نتیجه فروش یا عملکرد
                  فرد را ثابت نمی‌کند.
                </small>
              )}
            </label>
          )}
          {event ? (
            <p className={css.tip}>{event[1]}</p>
          ) : (
            <>
              <p>کدام راه با شرایط تو سازگارتر است؟ پیشنهاد را ویرایش کن یا راه خودت را بنویس.</p>
              <div className={css.grid}>
                {[defaultAction, alternatives[focus]].map((action, i) => (
                  <button
                    type="button"
                    className={'btn ' + css.option}
                    key={i}
                    onClick={(e) => {
                      const form = e.currentTarget.form!;
                      const field = form.elements.namedItem('action') as HTMLInputElement;
                      field.value = action;
                      (form.elements.namedItem('unit') as HTMLInputElement).value = track[2];
                      field.focus();
                    }}
                  >
                    {action}
                  </button>
                ))}
              </div>
              {p.suggestions
                .filter((v) => v.focus === focus)
                .map((v) => (
                  <div key={v.key} className={css.tile}>
                    <b>از برنامه هدف · {v.basis}</b>
                    <p>{v.title}</p>
                    <div className={css.row}>
                      <button
                        type="button"
                        className="btn"
                        onClick={(e) => {
                          const f = e.currentTarget.form!;
                          const action = f.elements.namedItem('action') as HTMLInputElement;
                          action.value = 'بررسی امکان اجرای پیشنهاد «' + v.title + '»';
                          (f.elements.namedItem('unit') as HTMLInputElement).value = 'بررسی';
                          updateGoal(1);
                          action.focus();
                        }}
                      >
                        انتخاب برای بررسی
                      </button>
                      <Link href={v.href} target="_blank" rel="noopener">
                        جزئیات ↗
                      </Link>
                    </div>
                  </div>
                ))}
              <label>
                اقدام انتخابی
                <input
                  key={focus}
                  name="action"
                  defaultValue={same?.action ?? defaultAction}
                  required
                  minLength={3}
                  maxLength={180}
                />
              </label>
            </>
          )}
          <div className={css.grid}>
            <label>
              تعداد کل تا {faDate(due)}
              <input
                name="target"
                inputMode="numeric"
                value={raw}
                onChange={(e) => setRaw(e.target.value)}
                aria-invalid={!valid}
                type="text"
                required
              />
            </label>
            <label>
              واحد
              <input
                key={focus + counter}
                name="unit"
                required
                readOnly={!!event}
                maxLength={30}
                defaultValue={event?.[2] ?? same?.unit ?? track[2]}
              />
            </label>
            <label>
              مسئول اجرا
              <input name="responsible" maxLength={60} minLength={2} defaultValue="خودم" required />
            </label>
          </div>
          {valid ? (
            <p>
              برای هر روز حدود {faInt(Math.ceil(goal / days))} مورد
              {p.minutes ? ' در ' + faInt(p.minutes) + ' دقیقه زمان آزاد' : ''}. این تعداد پیشنهادی است.
            </p>
          ) : (
            <p role="alert">تعداد را از ۱ تا ۱۰٬۰۰۰ وارد کن.</p>
          )}
          <div className={css.row}>
            <button
              type="button"
              className="btn"
              onClick={() => {
                paceChange(1);
                updateGoal(days);
              }}
            >
              آزمایش کوچک، روزی یک مورد
            </button>
            <Link href={event?.[3] ?? track[3]} target="_blank" rel="noopener">
              بررسی ابزار مرتبط ↗
            </Link>
          </div>
        </div>
      </div>
      <div hidden={step !== 3}>
        <div className={css.group}>
          <p className={css.tip}>
            {track[0]} · {faInt(goal)} مورد تا {faDate(due)}
          </p>
          <label>
            چه وقت و کجا شروع می‌کنی؟
            <input
              name="trigger"
              maxLength={180}
              minLength={3}
              required
              placeholder="بعد از باز کردن فروشگاه، پشت صندوق"
            />
          </label>
          <label>
            اگر این مانع پیش آمد
            <select value={problem} onChange={(e) => selectProblem(e.target.value)}>
              {Object.entries(barriers)
                .filter(([k]) => k !== 'none')
                .map(([k, [v]]) => (
                  <option key={k} value={k}>
                    {v}
                  </option>
                ))}
            </select>
          </label>
          <label>
            آن‌وقت چه کار می‌کنی؟
            <input
              name="fallback"
              key={problem}
              defaultValue={barriers[problem][0] + ' — ' + barriers[problem][1]}
              maxLength={240}
              minLength={3}
              required
            />
          </label>
          <label>
            از ۱۰ چقدر به انجام این کار مطمئنی؟ {faInt(confidence)}
            <input
              type="range"
              min="1"
              max="10"
              name="confidence"
              value={confidence}
              onChange={(e) => rate(+e.target.value)}
            />
          </label>
          {confidence < 7 && (
            <p className={css.tip}>
              چه تغییری اطمینانت را یک پله بیشتر می‌کند؟ می‌توانی به مرحله قبل برگردی و کار را کوچک‌تر کنی.
            </p>
          )}
          <small>ثبت تعهد هیچ پیام، تخفیف یا سفارشی را اجرا نمی‌کند.</small>
        </div>
      </div>
      <div className={css.row}>
        {step > 0 && (
          <button type="button" className="btn" onClick={() => set(step - 1)}>
            مرحله قبل
          </button>
        )}
        {step === 3 ? (
          <Submit label="تأیید و شروع برنامه" />
        ) : (
          <button
            type="button"
            className="btn btn-primary"
            onClick={(e) => {
              const f = e.currentTarget.form!;
              const fields = f.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>(
                'input[required], textarea[required]',
              );
              for (const el of fields)
                if (el.offsetWidth && (!el.reportValidity() || el.value.trim().length < el.minLength)) {
                  el.focus();
                  return;
                }
              if (step === 2 && !valid) {
                f.querySelector<HTMLInputElement>('[name=target]')?.focus();
                return;
              }
              set(step + 1);
            }}
          >
            ادامه به {titles[step + 1]}
          </button>
        )}
      </div>
    </form>
  );
}
export function Check({
  store,
  revision,
  done,
  target,
  prompt,
  automatic,
}: {
  automatic?: boolean;
  prompt: string;
  store: string;
  revision: number;
  done: number;
  target: number;
}) {
  const [b, set] = useState('none');
  return (
    <form action={saveGrowth} className={css.form}>
      <Hidden store={store} revision={revision} op="check" />
      <div className={css.grid}>
        <label>
          {automatic ? 'شمارش خودکار تا سقف تعهد' : 'مجموع انجام‌شده'} از {faInt(target)}
          <input
            key={done}
            readOnly={automatic}
            name="done"
            inputMode="numeric"
            required
            defaultValue={done}
            pattern="[0-9۰-۹٠-٩]+"
          />
        </label>
        <label>
          چه مانعی داشتی؟
          <select name="barrier" value={b} onChange={(e) => set(e.target.value)}>
            {Object.entries(barriers).map(([k, [v]]) => (
              <option key={k} value={k}>
                {v}
              </option>
            ))}
          </select>
        </label>
      </div>
      <p className={css.tip} aria-live="polite">
        {b === 'none' ? prompt : barriers[b][1]}
      </p>
      <label>
        یادداشت امروز (اختیاری)
        <input name="note" maxLength={300} />
      </label>
      <Submit label="ثبت پیشرفت" />
    </form>
  );
}

export function AskCoach({ draft }: { draft: string }) {
  const [value, setValue] = useState('');
  return (
    <>
      <label>
        پرسش من
        <textarea
          value={value}
          onChange={(e) => setValue(e.target.value)}
          name="text"
          required
          minLength={3}
          maxLength={600}
        />
      </label>
      {draft && (
        <button type="button" className="btn" disabled={!!value} onClick={() => setValue(draft)}>
          افزودن خلاصه برنامه برای بازبینی پیش از ارسال
        </button>
      )}
      <small>متن را بازبینی کن. فقط با زدن دکمه ارسال، همین متن در اختیار مربی قرار می‌گیرد.</small>
    </>
  );
}
