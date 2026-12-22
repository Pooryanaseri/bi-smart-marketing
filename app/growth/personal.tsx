'use client';
import { useEffect, useRef, useState } from 'react';
import { type Limits } from '@/lib/growth-target';
import { combine } from '@/lib/growth-dialog';
import { Hidden, Submit } from './session';
import { saveGrowth } from './actions';
import css from './growth.module.css';

export function TodayLimits({
  today,
  current,
  summary,
  ...fields
}: {
  today: string;
  current: Limits;
  summary: string;
  store: string;
  revision: number;
}) {
  const ref = useRef<HTMLDetailsElement>(null);
  const [draft, setDraft] = useState<Limits>();
  const [notice, setNotice] = useState('');
  useEffect(() => {
    if (!location.hash.startsWith('#today-limits')) return;
    const details = ref.current;
    if (!details) return;
    details.open = true;
    const params = new URLSearchParams(location.hash.split('?')[1] ?? '');
    if (params.has('day')) {
      const number = (key: string, max: number) => {
        const v = params.get(key);
        return v && /^\d+$/.test(v) && Number(v) <= max ? Number(v) : undefined;
      };
      if (params.get('day') === today && params.get('rev') === String(fields.revision)) {
        setDraft(
          combine(current, {
            minutes: number('minutes', 1440),
            budget: number('budget', 1e13),
            smsOnly: params.has('smsOnly'),
            noSms: params.has('noSms'),
            contacts: params.has('contacts'),
            addons: params.has('addons'),
          }),
        );
        setNotice('پیشنهاد گفت‌وگو را بررسی کن. فقط با تأیید تو در برنامه امروز اعمال می‌شود.');
      } else setNotice('روز یا شرایط تغییر کرده است. محدودیت‌ها را دوباره بررسی کن.');
      history.replaceState(history.state, '', '#today-limits');
    }
    details.scrollIntoView();
  }, [today, fields.revision, current]);
  const v = draft ?? current;
  return (
    <details id="today-limits" ref={ref} className="card card-body">
      <summary>محدودیت امروز {summary ? ' · ' + summary : '· زمان، هزینه و امکان اجرا'}</summary>
      {notice && (
        <p role="status" className={css.tip}>
          {notice}
        </p>
      )}
      <p>
        تا پایان امروز به وقت تهران. مبلغ یا زمان خالی یعنی همان مقدار تنظیمات فروشگاه. سقف کمتر ملاک است.
        تغییر این بخش، تعهد باز را تغییر نمی‌دهد.
      </p>
      <form key={draft ? 'draft' : 'saved'} action={saveGrowth} className={css.form}>
        <Hidden {...fields} op="todayLimits" />
        <input type="hidden" name="date" value={today} />
        <div className={css.grid}>
          <label>
            کل وقت امروز (دقیقه)
            <input inputMode="numeric" name="availableTime" defaultValue={v.minutes} />
          </label>
          <label>
            سقف هزینه مستقیم امروز (تومان)
            <input inputMode="numeric" name="availableMoney" defaultValue={v.budget} />
          </label>
          <label>
            پیامک
            <select name="smsPolicy" defaultValue={v.noSms ? 'deny' : v.smsOnly ? 'only' : 'normal'}>
              <option value="normal">طبق شرایط فروشگاه</option>
              <option value="only">فقط پیامک به مخاطبان مجاز</option>
              <option value="deny">بدون پیامک</option>
            </select>
          </label>
          <label>
            تماس تلفنی با مشتری
            <select name="noCalls" defaultValue={v.contacts ? 'yes' : 'no'}>
              <option value="no">طبق شرایط فروشگاه</option>
              <option value="yes">امروز تماس ندارم</option>
            </select>
          </label>
          <label>
            فروش مکمل
            <select name="noAddons" defaultValue={v.addons ? 'yes' : 'no'}>
              <option value="no">طبق شرایط فروشگاه</option>
              <option value="yes">امروز ممکن نیست</option>
            </select>
          </label>
        </div>
        <div className={css.row}>
          <Submit label="تأیید و محاسبه دوباره" />
          <button className="btn" type="submit" name="clear" value="yes" formNoValidate>
            بازگشت به تنظیمات فروشگاه
          </button>
        </div>
      </form>
    </details>
  );
}
