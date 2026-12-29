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
  infer,
  type Entry,
} from '@/modules/support/finding';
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
  const [hint, suggest] = useState('');
  const form = useRef<HTMLFormElement>(null);
  const b = row?.body;
  const [stage, setStage] = useState(b?.stage ?? 'open');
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
            onBlur={
              k === 'detail'
                ? (e) => {
                    const t = infer(e.target.value);
                    suggest(t === 'other' ? '' : 'موضوع پیشنهادی بر اساس واژه‌های متن · ' + topics[t]);
                  }
                : undefined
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
    warn('متن منتقل شد. عنوان، محتوای گزارش و دسترسی را پیش از ثبت بررسی کنید.');
    setPreview('');
  }
  return (
    <form
      ref={form}
      className={'stack-form ' + css.editor}
      action={submit}
      onReset={(e) => e.preventDefault()}
    >
      {coach && !row && (
        <details>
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
      {input('title')}
      {input('detail')}
      {input('outcome')}
      <small>{hint || 'اگر هیچ دسته‌ای مناسب نیست، «مسئله اختصاصی» را نگه دارید.'}</small>
      <div className={css.grid}>
        {select('موضوع', 'topic', topics, b?.topic ?? 'other')}
        {select('اثر احتمالی بر', 'impact', impact, b?.impact ?? 'other')}
      </div>
      <details open={coach || !!row}>
        <summary>شواهد و اولویت مسئله</summary>
        {input('example')}
        {input('reason')}
        <div className={css.grid}>
          {select('شدت', 'severity', levels, b?.severity)}
          {select('فوریت', 'urgency', levels, b?.urgency)}
          {select('اطمینان به تشخیص', 'confidence', levels, b?.confidence ?? 1)}
        </div>
      </details>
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
        {input('person')}
        {input('metric')}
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
