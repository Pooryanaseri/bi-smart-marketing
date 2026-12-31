'use client';
import {outcomes} from '@/modules/support/economic';
import {Choice} from '../support/choice';
import SolarDate from '../solar-date';
import { useActionState, useState, useRef } from 'react';
import {
  fields,
  historyFields,
  impact,
  levels,
  topics,
  stages,
  template,
  parseReport,
  type Entry,
} from '@/modules/support/finding';
import { catalog, groups, keys, detect, type Key } from '@/modules/support/topics';
import type { Warning } from '@/modules/support/diagnosis';
import css from './intake.module.css';

export function Editor({
  row,
  barriers = [],
  intro,
  alert,
  coach,
  save,
}: {
  barriers?: string[];
  row?: Entry;
  intro?: boolean;
  alert?: Warning;
  coach: boolean;
  save: (previous: string, form: FormData) => Promise<string>;
}) {
  const [error, submit, busy] = useActionState(save, '');
  const [warning, warn] = useState('');
  const [preview, setPreview] = useState('');

  const form = useRef<HTMLFormElement>(null);
  const b =
    row?.body ??
    (alert
      ? ({ ...alert, impact: alert.topic === 'margin' ? 'profit' : 'revenue', manual: true } as Partial<
          Entry['body']
        >)
      : undefined);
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
    if (b?.signal) return;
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
            : 'شرح مسئله و مشاهدات شما'
          : k === 'title'
            ? 'عنوان مسئله'
            : fields[k]}
        {k === 'title' ? (
          <input
            name={k}
            required={!!row || main === 'auto' || main === 'other'}
            maxLength={160}
            readOnly={!!b?.signal}
            defaultValue={b?.title}
            placeholder="مثلاً تأخیر در پاسخ‌گویی به متقاضیان"
          />
        ) : (
          <textarea
            name={k}
            readOnly={!!b?.signal && ['example', 'metric'].includes(k)}
            defaultValue={b?.[k]}
            placeholder={
              k === 'detail' && !coach
                ? 'چه اتفاقی افتاده؟ چه زمانی و کجا؟'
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
    // Imported plans are historical notes, never executable actions.
    const notes = (['action', 'person', 'metric'] as const).flatMap((key) => {
      if (!data[key]) return [];
      const note = fields[key] + ' · ' + data[key];
      delete data[key];
      return [note];
    });
    if (notes.length) data.detail = [data.detail, ...notes].filter(Boolean).join('\n');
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
  if (intro)
    return (
      <form className={'stack-form ' + css.editor} action={submit}>
        <input type="hidden" name="kind" value="intro" />
        <label>
          چه می‌فروشید، مشتریان شما چه کسانی هستند و چه هدفی دارید؟
          <textarea name="detail" required rows={4} maxLength={8000} defaultValue={b?.detail} />
        </label>
        <label>
          <input type="checkbox" name="shared" defaultChecked={row?.shared} /> نمایش به{' '}
          {coach ? 'مالک' : 'مربیان مجاز'}
        </label>
        {error && <p role="alert">{error}</p>}
        <button className="btn btn-primary" disabled={busy}>
          ذخیره معرفی
        </button>
      </form>
    );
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
      {coach && !row && !alert && (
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
      <p>کدام مشکل بارها تکرار شده یا یک بار خسارت جدی داشته است؟ یک نمونه به‌تنهایی علت را ثابت نمی‌کند.</p>
      {!row && !alert && (
        <label>
          نمونه مشکل تکرارشونده
          <select
            defaultValue=""
            onChange={(e) => {
              const el = form.current?.querySelector<HTMLInputElement>('[name=title]');
              if (el && e.target.value) {
                el.value = e.target.value;
                refresh();
              }
            }}
          >
            <option value="">انتخاب یا نوشتن عنوان</option>
            {[
              ...barriers.map((v) => 'انصراف به دلیل ' + v),
              'کاهش مراجعه',
              'مراجعه زیاد و خرید کم',
              'کاهش خرید مجدد',
              'افت حاشیه سود',
              'تأخیر در وصول',
              'کمبود موجودی',
              'هزینه بالای تبلیغات',
            ].map((v) => (
              <option key={v}>{v}</option>
            ))}
          </select>
        </label>
      )}
      {input('title')}
      <div className={css.grid}>
        {Object.entries(historyFields).map(([k, vs]) => (
          <label key={k}>
            {k}
            <select disabled={!!b?.signal} name={k} defaultValue={b?.pattern?.[k] ?? ''}>
              <option value="">مشخص نشده</option>
              {vs.map((v) => (
                <option key={v}>{v}</option>
              ))}
            </select>
          </label>
        ))}
      </div>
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
          <select disabled={!!b?.signal} value={main} onChange={(e) => choose(e.target.value as typeof main)}>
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
          {coach?<details><summary>هزینه و امکان اجرا · اختیاری</summary>
            <p>برای مقایسه مسائل نزدیک، اثر مالی، اطمینان، هزینه، دشواری و زمان را در نظر می‌گیریم. موعد گذشته مقدم است.</p>
            {select('هزینه نسبی','expense',levels,b?.expense)}
            {select('دشواری اجرا','effort',levels,b?.effort)}
            {select('زمان تا نتیجه','delay',levels,b?.delay)}
          </details>:['expense','effort','delay'].map(k=><input key={k} type="hidden" name={k} value={b?.[k as 'expense'|'effort'|'delay']??''}/>)}
          {select('شدت', 'severity', levels, b?.severity)}
          {select('فوریت', 'urgency', levels, b?.urgency)}
          {coach ? (
            select('اطمینان به تشخیص', 'confidence', levels, b?.confidence ?? 1)
          ) : (
            <input type="hidden" name="confidence" value={b?.confidence ?? 1} />
          )}
        </div>
      </details>
      {(main !== 'auto' || matches.length === 1) && (
        <p role="status">
          پیشنهاد بررسی ·{' '}
          {main === 'other'
            ? 'یک نمونه واقعی، زمان رخداد و پیامد آن را ثبت کنید.'
            : catalog[main === 'auto' ? matches[0].key : main].probe}
        </p>
      )}
      <label>
        برای بررسی مسئله از این به بعد چه چیزی ثبت شود؟ (اختیاری)
        <textarea
          name="collect"
          rows={2}
          maxLength={1000}
          defaultValue={b?.collect}
          placeholder="مثلاً فروشنده در پایان هر شیفت تعداد مراجعه، تعداد خرید و علت نخریدن را ثبت کند."
        />
      </label>
      <strong className={css.group}>۳ · برنامه پیگیری</strong>
      <label>
        وضعیت پیگیری
        <select name="stage" value={stage} onChange={(e) => setStage(e.target.value as typeof stage)}>
          {Object.entries(stages)
            .filter(([v]) => v !== 'doing' || b?.stage === 'doing')
            .map(([v, t]) => (
              <option key={v} value={v}>
                {t}
              </option>
            ))}
        </select>
      </label>
      <details open={stage !== 'open'}>
        <summary>یادداشت پیگیری و مرور نتیجه</summary>
        {b?.stage === 'doing' ? (
          <>
            {input('action')}
            <label>
              روز اجرا
              <SolarDate name="actionDay" defaultValue={b?.actionDay} />
            </label>
            {input('person')}
            {input('metric')}
          </>
        ) : (
          <>
            <input type="hidden" name="metric" value={b?.metric ?? ''} />
            <small>پس از تأیید مالک، اقدام و زمان‌بندی را در «پیشنهاد و اقدام» تعیین کنید.</small>
          </>
        )}
        <label>
          تاریخ مرور
          <SolarDate name="due" required={stage === 'doing'} defaultValue={b?.due} />
        </label>
        <label>نتیجه بازبینی<Choice name="result" items={outcomes} limit={1000} value={b?.result}/></label>
      </details>
      <label>
        <input type="checkbox" name="shared" defaultChecked={row?.shared} /> نمایش تمام این نوشته به{' '}
        {coach ? 'مالک فروشگاه' : 'مربیان مجاز فروشگاه'}
      </label>
      <small>اگر تیک نزنید فقط خودتان این نوشته را در اپ می‌بینید. اطلاعات هویتی مشتریان را ننویسید.</small>
      {alert && (
        <label>
          <input type="checkbox" name="checked" required /> شواهد را بررسی کردم و ثبت این مسئله را تأیید
          می‌کنم.
        </label>
      )}
      {error && <p role="alert">{error}</p>}
      <button type="submit" className="btn btn-primary" disabled={busy || !!preview}>
        {busy ? 'در حال ثبت…' : row ? 'ذخیره تغییرات' : 'ثبت در پرونده'}
      </button>
    </form>
  );
}
