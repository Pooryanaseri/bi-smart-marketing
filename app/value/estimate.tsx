'use client';
import { useState } from 'react';
import { amount, netRange } from '@/lib/commercial';
import { faToman } from '@/lib/format';
export default function Estimate({
  mid,
  lo,
  hi,
  knownFee,
}: {
  knownFee: number | null;
  mid: number;
  lo: number;
  hi: number;
}) {
  const [fee, setFee] = useState(knownFee == null ? '' : String(knownFee)),
    [other, setOther] = useState('');
  const result = netRange(mid, lo, hi, amount(fee), amount(other));
  return (
    <>
      <p>
        {knownFee == null
          ? 'برای این بازه کل هزینه اشتراک مشخص نیست.'
          : 'سهم اشتراک را از مبلغ ثبت‌شده مدیر حساب کردیم.'}{' '}
        هزینه پیام و موارد کسرشده در سود فاکتور را دوباره وارد نکن. اعداد فقط در این صفحه می‌مانند.
      </p>
      <label>
        سهم اشتراک (تومان)
        <input
          inputMode="numeric"
          readOnly={knownFee != null}
          value={fee}
          onChange={(e) => setFee(e.target.value)}
        />
      </label>
      <label>
        سایر هزینه‌ها شامل وقت اجرا (تومان)
        <input inputMode="numeric" value={other} onChange={(e) => setOther(e.target.value)} />
      </label>
      <p aria-live="polite">
        {result
          ? 'مانده برآوردی ' +
            faToman(result.estimate) +
            ' · بازه تقریبی ۹۵٪ از ' +
            faToman(result.lower) +
            ' تا ' +
            faToman(result.upper) +
            ' · ' +
            (result.lower > 0
              ? 'شواهد به نفع پوشش هزینه‌هاست.'
              : result.upper < 0
                ? 'هزینه‌ها پوشش داده نشده‌اند.'
                : 'پوشش هزینه‌ها هنوز روشن نیست.')
          : 'هر دو مبلغ را به عدد صحیح وارد کن. اگر هزینه‌ای نداشتی صفر بگذار.'}
      </p>
    </>
  );
}
