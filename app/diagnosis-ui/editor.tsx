'use client';
import { useActionState, useState, useRef } from 'react';
import {
  fields,
  impact,
  levels,
  topics,
  stages,
  template,
  parseReport,
  type Entry,
} from '@/modules/support/finding';
import { catalog, groups, keys, detect, type Key } from '@/modules/support/topics';
import css from './intake.module.css';

export function Editor({
  row,
  coach,
  save,
}: {
  row?: Entry;
  coach: boolean;
  save: (previous: string, form: FormData) => Promise<string>;
}) {
  const [error, submit, busy] = useActionState(save, '');
  const [warning, warn] = useState('');
  const [preview, setPreview] = useState('');

  const form = useRef<HTMLFormElement>(null);
  const b = row?.body;
  const [stage, setStage] = useState(b?.stage ?? 'open');
  const [main, setMain] = useState<keyof typeof topics | 'auto'>(
    b?.manual || (b?.topic && b.topic !== 'other') ? (b?.topic ?? 'other') : 'auto',
  );
  const [related, relate] = useState<Key[]>(b?.related ?? []);
  const [matches, setMatches] = useState(() => detect(b?.title, b?.detail, b?.example, b?.reason));
  function refresh() {
    const el = form.current;
    if (el)
      setMatches(
        detect(
          ...['title', 'detail', 'example', 'reason'].map(
            (name) => (el.elements.namedItem(name) as HTMLInputElement)?.value,
          ),
        ),
      );
  }
  function choose(key: typeof main) {
    setMain(key);
    relate((old) => old.filter((k) => k !== key));
  }
  function options() {
    return groups.map((g) => (
      <optgroup key={g} label={g}>
        {keys
          .filter((k) => catalog[k].group === g)
          .map((k) => (
            <option key={k} value={k}>
              {topics[k]}
            </option>
          ))}
      </optgroup>
    ));
  }
  function select(label: string, key: string, options: Record<string, string>, value: string | number = 2) {
    return (
      <label>
        {label}
        <select name={key} defaultValue={value}>
          {Object.entries(options).map(([v, t]) => (
            <option key={v} value={v}>
              {t}
            </option>
          ))}
        </select>
      </label>
    );
  }
  function input(k: keyof typeof fields) {
    return (
      <label key={k}>
        {k === 'detail'
          ? coach
            ? 'تحلیل مربی یا متن گزارش بیرونی'
            : 'کسب‌وکارتان را معرفی کنید و دغدغه‌تان را بنویسید'
          : k === 'title'
            ? 'عنوان مسئله یا معرفی کسب‌وکار (ضروری)'
            : fields[k]}
        {k === 'title' ? (
          <input
            name={k}
            required
            maxLength={160}
            defaultValue={b?.title}
            placeholder="مثلاً تأخیر در پاسخ‌گویی به متقاضیان"
          />
        ) : (
          <textarea
            name={k}
            defaultValue={b?.[k]}
            placeholder={
              k === 'detail' && !coach
                ? 'چه می‌فروشید و به چه کسانی؟ بزرگ‌ترین دغدغه چیست؟ چه کارهایی را قبلاً امتحان کرده‌اید؟'
                : k === 'outcome'
                  ? 'در سه ماه آینده چه تغییری انتظار دارید؟'
                  : undefined
            }
            maxLength={k === 'detail' ? 8000 : 1000}
            rows={k === 'detail' ? 5 : 2}
            required={
              (stage === 'doing' && ['action', 'person', 'metric'].includes(k)) ||
              (stage === 'closed' && k === 'result')
            }
          />
        )}
      </label>
    );
  }
  function apply() {
    const data = parseReport(preview);
    for (const [key, value] of Object.entries(data)) {
      const el = form.current?.elements.namedItem(key) as HTMLTextAreaElement;
      if (
        value &&
        ((key === 'title' && value.includes('\n')) || el.value.trim() || value.length > el.maxLength)
      ) {
        warn('متن طولانی است یا یکی از کادرهای مقصد قبلاً پر شده است. متن را بررسی کنید.');
        return;
      }
    }
    for (const [key, value] of Object.entries(data))
      if (value) (form.current?.elements.namedItem(key) as HTMLTextAreaElement).value = value;
    refresh();
    warn('متن منتقل شد. عنوان، محتوای گزارش و دسترسی را پیش از ثبت بررسی کنید.');
    setPreview('');
  }
  return (
    <form
      ref={form}
      className={'stack-form ' + css.editor}
      action={submit}
      onInput={(e) => {
        if (['title', 'detail', 'example', 'reason'].includes((e.target as HTMLInputElement).name)) refresh();
      }}
      onReset={(e) => e.preventDefault()}
    >
      {coach && !row && (
        <details className={css.upload}>
          <summary>ورود گزارش بیرون از کیمیا</summary>
          <p>
            برای هر مسئله یک فایل متنی با کدگذاری UTF-8 آماده کنید یا متن گزارش را در کادر تحلیل بچسبانید.
            فایل عادی به بخش شرح می‌رود.
          </p>
          <a
            download="Kimia-interview.txt"
            href={'data:text/plain;charset=utf-8,' + encodeURIComponent('\uFEFF' + template)}
          >
            دریافت فرم متنی خالی برای جلسه
          </a>
          <input
            aria-label="فایل تحلیل"
            type="file"
            accept=".txt,text/plain"
            onChange={async (e) => {
              const file = e.target.files?.[0];
              e.target.value = '';
              warn('');
              setPreview('');
              if (!file) return;
              try {
                if (file.size > 64000 || !file.name.toLowerCase().endsWith('.txt')) throw Error();
                const text = new TextDecoder('utf-8', { fatal: true }).decode(await file.arrayBuffer());
                if (!text.trim() || text.includes('\0')) throw Error();
                setPreview(text);
              } catch {
                warn('فایل متنی UTF-8 تا ۶۴ کیلوبایت انتخاب کنید.');
              }
            }}
          />
          {preview && (
            <>
              <label>
                پیش‌نمایش فایل
                <textarea rows={6} value={preview} onChange={(e) => setPreview(e.target.value)} />
              </label>
              <button className="btn" type="button" onClick={apply}>
                انتقال به فرم
              </button>
              <button type="button" className="btn" onClick={() => setPreview('')}>
                لغو ورود فایل
              </button>
            </>
          )}
          <p role="status">{warning}</p>
        </details>
      )}
      <strong className={css.group}>۱ · شرح مسئله</strong>
      {input('title')}
      {input('detail')}
      {input('outcome')}
      <strong className={css.group}>۲ · موضوع و اولویت</strong>
      <div aria-live="polite">
        {matches.length > 0 ? (
          <>
            <small>
              {matches.length === 1
                ? 'پیشنهاد از روی متن'
                : 'چند موضوع دیده شد. برای انتخاب موضوع اصلی روی آن بزنید.'}
            </small>
            <div className={css.suggestions}>
              {matches.map(({ key, phrase }) => (
                <button
                  type="button"
                  className="btn"
                  key={key}
                  aria-pressed={main === key}
                  onClick={() => choose(key)}
                >
                  {topics[key]} · «{phrase}»
                </button>
              ))}
            </div>
          </>
        ) : (
          <small>اگر موضوع روشنی پیدا نشود، متن با عنوان «مسئله اختصاصی» حفظ می‌شود.</small>
        )}
      </div>
      <div className={css.grid}>
        <input type="hidden" name="mode" value={main === 'auto' ? 'auto' : 'manual'} />
        <input type="hidden" name="topic" value={main === 'auto' ? 'other' : main} />
        <label>
          موضوع اصلی
          <select value={main} onChange={(e) => choose(e.target.value as typeof main)}>
            <option value="auto">پیشنهاد خودکار فقط برای یک موضوع</option>
            <option value="other">مسئله اختصاصی بدون تشخیص خودکار</option>
            {options()}
          </select>
        </label>
        {select('اثر احتمالی بر', 'impact', impact, b?.impact ?? 'other')}
      </div>
      <details open={!!related.length || matches.length > 1}>
        <summary>موضوعات مرتبط، اختیاری</summary>
        <small>
          برای موضوعاتی که اقدام یا موعد جدا دارند، نوشته جدا ثبت کنید. موضوع مرتبط جای موضوع اصلی را
          نمی‌گیرد.
        </small>
        <label>
          افزودن موضوع مرتبط
          <select
            value=""
            onChange={(e) => {
              const key = e.target.value as Key;
              if (key && key !== main && !related.includes(key)) relate([...related, key]);
            }}
          >
            <option value="">انتخاب کنید</option>
            {options()}
          </select>
        </label>
        <div className={css.suggestions}>
          {related.map((k) => (
            <label key={k}>
              <input
                type="checkbox"
                name="related"
                value={k}
                checked
                onChange={() => relate(related.filter((v) => v !== k))}
              />
              {topics[k]}
            </label>
          ))}
        </div>
      </details>
      <details open={coach || !!row}>
        <summary>شواهد و اولویت مسئله</summary>
        <div className={css.grid}>
          {input('example')}
          {input('reason')}
        </div>
        <div className={css.grid}>
          {select('شدت', 'severity', levels, b?.severity)}
          {select('فوریت', 'urgency', levels, b?.urgency)}
          {select('اطمینان به تشخیص', 'confidence', levels, b?.confidence ?? 1)}
        </div>
      </details>
      <strong className={css.group}>۳ · برنامه پیگیری</strong>
      <label>
        وضعیت پیگیری
        <select name="stage" value={stage} onChange={(e) => setStage(e.target.value as typeof stage)}>
          {Object.entries(stages).map(([v, t]) => (
            <option key={v} value={v}>
              {t}
            </option>
          ))}
        </select>
      </label>
      <details open={stage !== 'open' || !!row || coach}>
        <summary>برنامه اقدام و مرور نتیجه</summary>
        {input('action')}
        <div className={css.grid}>
          {input('person')}
          {input('metric')}
        </div>
        <label>
          تاریخ مرور (میلادی)
          <input type="date" name="due" required={stage === 'doing'} defaultValue={b?.due} />
        </label>
        {input('result')}
      </details>
      <label>
        <input type="checkbox" name="shared" defaultChecked={row?.shared} /> نمایش تمام این نوشته به{' '}
        {coach ? 'مالک فروشگاه' : 'مربیان مجاز فروشگاه'}
      </label>
      <small>اگر تیک نزنید فقط خودتان این نوشته را در اپ می‌بینید. اطلاعات هویتی مشتریان را ننویسید.</small>
      {error && <p role="alert">{error}</p>}
      <button type="submit" className="btn btn-primary" disabled={busy || !!preview}>
        {busy ? 'در حال ثبت…' : row ? 'ذخیره تغییرات' : 'ثبت در پرونده'}
      </button>
    </form>
  );
}
