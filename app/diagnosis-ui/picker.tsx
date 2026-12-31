'use client';
import { useActionState, useState } from 'react';
import { catalog, groups as sections, type Key } from '@/modules/support/topics';
import { causes } from '@/modules/support/causes';
import { historyFields, levels, impact } from '@/modules/support/finding';
import css from './intake.module.css';

type Save = (s: string, f: FormData) => Promise<string>;
export function Picker({ coach, barriers, save, signal }: { coach:boolean; barriers: string[]; save: Save; signal?: string }) {
  const [topic, set] = useState<Key | ''>('');
  const [error, send, busy] = useActionState(save, '');
  const key = (signal as Key) || topic;
  return (
    <form action={send} className={css.editor}>
      {signal ? (
        <input type="hidden" name="topic" value={key} />
      ) : (
        <label>
          مسئله تکرارشونده یا مهم
          <select name="topic" required value={topic} onChange={(e) => set(e.target.value as Key)}>
            <option value="">انتخاب موضوع</option>
            {sections.map((g) => (
              <optgroup key={g} label={g}>
                {(Object.keys(catalog) as Key[])
                  .filter((k) => catalog[k].group === g)
                  .map((k) => (
                    <option key={k} value={k}>
                      {catalog[k].label}
                    </option>
                  ))}
              </optgroup>
            ))}
          </select>
        </label>
      )}
      {key && (
        <div key={key}>
          <small>{catalog[key].probe}</small>
          <p>علت‌های احتمالی را انتخاب کنید. اگر هنوز مشخص نیست، خالی بگذارید.</p>
          <div className={css.grid}>
            {causes(key, barriers).map((t) => (
              <label key={t}>
                <input type="checkbox" value={t} name="cause" /> {t}
              </label>
            ))}
          </div>
          <div className={css.grid}>
            {!signal && (
              <label>
                تکرار
                <select name="تکرار" defaultValue="نامشخص">
                  {historyFields.تکرار.map((t) => (
                    <option key={t}>{t}</option>
                  ))}
                </select>
              </label>
            )}
            <label>
              اثر بر
              <select name="impact" defaultValue={['margin', 'costs'].includes(key) ? 'profit' : 'revenue'}>
                {Object.entries(impact).map(([k, t]) => (
                  <option key={k} value={k}>
                    {t}
                  </option>
                ))}
              </select>
            </label>
            {['severity', 'urgency'].map((name, i) => (
              <label key={name}>
                {i ? 'فوریت' : 'شدت'}
                <select name={name} defaultValue="2">
                  {Object.entries(levels).map(([k, t]) => (
                    <option value={k} key={k}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
            ))}
          </div>
          {coach&&<details>
            <summary>برآورد مربی برای اولویت‌بندی (اختیاری)</summary>
            <div className={css.grid}>
              {Object.entries({expense:'هزینه نسبی',effort:'دشواری اجرا',delay:'زمان تا نتیجه',confidence:'اطمینان به تشخیص'}).map(([name,label])=>
                <label key={name}>{label}
                  <select name={name} defaultValue="">
                    <option value="">برآورد نشده</option>
                    {Object.entries(levels).map(([k,t])=><option value={k} key={k}>{t}</option>)}
                  </select>
                </label>)}
            </div>
          </details>}
          <details>
            <summary>توضیح یا علت دیگر (اختیاری)</summary>
            <textarea name="detail" maxLength={1000} />
          </details>
          <button disabled={busy} className="btn btn-primary">
            ثبت در پرونده مشترک
          </button>
        </div>
      )}
      {error && <p role="alert">{error}</p>}
    </form>
  );
}
