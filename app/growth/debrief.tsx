'use client';
import { useState } from 'react';
import { reviewAdvice, type assessmentBasis, type Observation } from '@/lib/growth-review';
import type { CampaignSignal } from '@/modules/coaching/events';
import { faDate, faInt } from '@/lib/format';
import { toLatinDigits } from '@/lib/digits.mjs';
import css from './growth.module.css';

export function Debrief({
  plan,
  end,
  campaigns,
}: {
  plan: ReturnType<typeof assessmentBasis>;
  end?: Observation;
  campaigns: CampaignSignal[];
}) {
  const [campaign, choose] = useState(''),
    [disrupted, record] = useState(''),
    [outcome, rate] = useState('unknown'),
    [time, setTime] = useState(''),
    [raw, enter] = useState('');
  const digits = toLatinDigits(raw.trim().replace(/[٬,]/g, ''));
  const valid = /^\d+$/.test(digits) && Number(digits) <= 1e14;
  const advice = reviewAdvice(plan, {
    actualMinutes: /^\d+$/.test(toLatinDigits(time.trim())) ? Number(toLatinDigits(time.trim())) : undefined,
    observation: end,
    campaign: campaigns.find((c) => c.id === campaign),
    disrupted,
    outcome,
    extraCost: valid ? Number(digits) : undefined,
  });
  return (
    <>
      {campaigns.length > 0 && (
        <label>
          اگر اقدام تو همین کمپین بوده، نتیجه‌اش را به مرور وصل کن
          <select name="campaign" value={campaign} onChange={(e) => choose(e.target.value)}>
            <option value="">بدون اتصال</option>
            {campaigns.map((c) => (
              <option key={c.id} value={c.id}>
                {c.name} · {faDate(c.started)}
              </option>
            ))}
          </select>
          <small>
            آخرین گزارش موجود ذخیره می‌شود. در صورت ناتمام بودن سنجش، برای ثبت نتیجه نهایی صبر کن.
          </small>
        </label>
      )}
      {(!!plan.portfolio || (advice.final && !!plan.minuteValue)) && (
        <label>
          زمان واقعی اجرا در این هفته به دقیقه، با نرخ هر دقیقه {faInt(plan.minuteValue ?? 0)} تومان
          <input
            name="actualMinutes"
            value={time}
            onChange={(e) => setTime(e.target.value)}
            inputMode="numeric"
            pattern="[0-9۰-۹٠-٩]+"
            maxLength={7}
          />
          <small>هزینه این زمان را در مبلغ زیر دوباره وارد نکن.</small>
        </label>
      )}

      {(!!plan.portfolio || advice.final) && (
        <label>
          کل هزینه مستقیم هفته، شامل همه اجزا (تومان)
          <input
            name="extraCost"
            inputMode="numeric"
            pattern="[0-9۰-۹٠-٩٬,]+"
            maxLength={20}
            value={raw}
            onChange={(e) => {
              const s = e.target.value;
              enter(s);
              const value = toLatinDigits(s.replace(/[٬,]/g, ''));
              e.target.setCustomValidity(
                !s || (/^\d+$/.test(value) && Number(value) <= 1e14) ? '' : 'مبلغ معتبر وارد کن.',
              );
            }}
            placeholder="بدون هزینه، صفر بنویس. اگر نمی‌دانی خالی بگذار."
          />
          <small>
            فقط هزینه‌ای مثل تبلیغ را بنویس که در سود فاکتورها نیامده. تخفیف ثبت‌شده را دوباره کم نکن. گزارش
            کمپین جداگانه محاسبه می‌شود.
          </small>
        </label>
      )}
      <label>
        چه اتفاق دیگری ممکن است نتیجه را عوض کرده باشد؟
        <input
          name="disrupted"
          value={disrupted}
          onChange={(e) => record(e.target.value)}
          maxLength={200}
          placeholder="فقط اگر اتفاق افتاده، مانند تعطیلی یا جهش قیمت"
        />
        <small>با ثبت این مورد، دوره در پیشنهاد تکرار روش لحاظ نمی‌شود.</small>
      </label>
      <label>
        نتیجه مورد انتظار تا چه حد محقق شد؟
        <select name="outcome" value={outcome} onChange={(e) => rate(e.target.value)}>
          <option value="unknown">شواهد کافی ندارم</option>
          <option value="met">به نتیجه رسیدم</option>
          <option value="partial">بخشی از نتیجه حاصل شد</option>
          <option value="miss">به نتیجه نرسیدم</option>
        </select>
      </label>
      <aside className={css.tip} aria-live="polite">
        <strong>پرسش مربی پیش از تصمیم</strong>
        {advice.change != null && (
          <p>اختلاف سود پس از هزینه و زمان با مبنای مقایسه · {faInt(advice.change)} تومان</p>
        )}
        {advice.conflict && advice.kind !== 'conflict' && <p>برداشت تو و عدد ثبت‌شده با هم فرق دارند.</p>}
        <p>{advice.question}</p>
      </aside>
    </>
  );
}
