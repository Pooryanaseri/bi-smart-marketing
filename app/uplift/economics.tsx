'use client';
import { useState } from 'react';
import { economicEffect } from '@/lib/growth-evidence';
import type { HoldoutEffect } from '@/modules/uplift';
import { faTomanCompact } from '@/lib/format';

export function Economics({ effect }: { effect: HoldoutEffect }) {
  const [fees, set] = useState(['', '', '']);
  const result = economicEffect(
    effect,
    fees.map((x) => (/^\d+$/.test(x) ? Number(x) : NaN)),
  );
  return (
    <details className="home-more">
      <summary>آیا بازاریابی هزینه‌های اضافی را پوشش داد؟</summary>
      <p>
        برای همان دوره و مشتریان بالا، فقط هزینه‌های اضافی را به تومان وارد کنید. هزینه پیام و تخفیف ثبت‌شده
        قبلاً کسر شده‌اند. برای هزینه‌ای که ندارید صفر بگذارید. این محاسبه ذخیره نمی‌شود.
      </p>
      {['سهم اشتراک این دوره', 'ارزش زمان صرف‌شده', 'سایر هزینه‌های اجرا'].map((label, i) => (
        <label key={label} style={{ display: 'grid', marginBlock: 8 }}>
          {label}
          <input
            inputMode="numeric"
            value={fees[i]}
            onChange={(e) =>
              set(
                fees.map((v, k) =>
                  k === i
                    ? e.target.value
                        .replace(/[۰-۹٠-٩]/g, (d) => String(d.charCodeAt(0) % 16))
                        .replace(/[,٬]/g, '')
                        .trim()
                    : v,
                ),
              )
            }
          />
        </label>
      ))}
      <output aria-live="polite">
        {result ? (
          <>
            سود افزایشی برآوردی پس از هزینه‌ها {faTomanCompact(result.value)} · بازه تقریبی ۹۵٪ از{' '}
            {faTomanCompact(result.low)} تا {faTomanCompact(result.high)} ·{' '}
            {result.status === 'positive'
              ? 'مثبت'
              : result.status === 'negative'
                ? 'منفی'
                : 'نتیجه نامشخص است'}
          </>
        ) : (
          'سه مبلغ صحیح و نامنفی لازم است.'
        )}
      </output>
      <p>این برآورد اثر بازاریابی روی گروه مقایسه‌شده را می‌سنجد. اثر کل اپ به ارزیابی جداگانه نیاز دارد.</p>
    </details>
  );
}
