'use client';
import { useState } from 'react';
import { sales, type Profile } from '@/modules/support/audience';
import { choices, labels } from '@/modules/support/options';
export default function ProfileInputs({ p }: { p: Profile }) {
  const [model, set] = useState(p.model);
  return (
    <>
      <label>
        مدل فروش
        <select name="model" value={model} onChange={(e) => set(e.target.value as Profile['model'])}>
          {Object.entries(sales).map(([v, t]) => (
            <option key={v} value={v}>
              {t}
            </option>
          ))}
        </select>
      </label>
      {Object.entries(choices(p.industry, ['credit', 'mixed'].includes(model))).map(([k, opts]) => {
        const key = k as keyof typeof labels;
        const v = String(k === 'channels' ? (p.sources ?? '') : (p[k as keyof Profile] ?? '')).split('، ');
        const defaults: Record<string, string> = {
          in_store: 'حضوری',
          website: 'وب‌سایت',
          social: 'شبکه‌های اجتماعی',
        };
        const inherited =
          k === 'channels' && !p.sources
            ? p.channels
                .split(',')
                .map((t) => defaults[t])
                .filter(Boolean)
            : [];
        const list = [...opts, 'نمی‌دانم'];
        return (
          <details key={k}>
            <summary>
              {labels[key]} · {v.filter(Boolean).join('، ') || 'انتخاب کنید'}
            </summary>
            {list.map((t) => (
              <label key={t} style={{ display: 'block' }}>
                <input
                  type="checkbox"
                  name={'pick-' + k}
                  value={t}
                  defaultChecked={v.includes(t) || inherited.includes(t)}
                />{' '}
                {t}
              </label>
            ))}
            <label>
              سایر
              <input name={k} maxLength={300} defaultValue={v.filter((t) => !list.includes(t)).join('، ')} />
            </label>
          </details>
        );
      })}
    </>
  );
}
