import { FilterLink } from '../filter-link';
import type { GoalStatus } from '@/modules/goals';
import type { PoolClient } from 'pg';
import type { Journal } from '@/modules/coaching';
import { analyticsAsOf } from '@/lib/as-of';
import { liveGoal, pulseAdvice, type Pulse } from '@/lib/growth-pulse';

export async function readPulse(db: PoolClient, j: Journal | null) {
  if (
    !j ||
    !(await db.query("SELECT to_regprocedure('public.owner_growth_pulse()') IS NOT NULL AND to_regclass('public.revenue_goals') IS NOT NULL AS ready")).rows[0]
      .ready
  )
    return null;
  const f: Pulse = (await db.query('SELECT public.owner_growth_pulse() AS pulse')).rows[0].pulse;
  return f;
}
export function displayPulse(raw: Pulse | null, j: Journal | null, g: GoalStatus) {
  if (!raw || !j) return null;
  const f = liveGoal(raw, g, !!j.active);
  return { ...pulseAdvice(f, j, analyticsAsOf()), stamp: f.stamp, slots: f.slots, scanned: f.scanned };
}
export function PulseCard({
  value: v,
  compact = false,
  coach = false,
  children,
}: {
  value: Awaited<ReturnType<typeof displayPulse>>;
  compact?: boolean;
  coach?: boolean;
  children?: React.ReactNode;
}) {
  if (!v) return null;
  return (
    <section
      className="card card-body"
      style={{
        overflowWrap: 'anywhere',
        borderInlineStart: '4px solid var(--primary,#008678)',
      }}
    >
      <strong>مربی رشد · {v.heading}</strong>
      <p>{v.text}</p>
      {children}
      {v.scheduleLine && <p>{v.scheduleLine}</p>}
      {!compact && v.next && v.next !== v.text && <p>{v.next}</p>}
      {!compact && v.reasons.length > 0 && (
        <details open={!!v.market}>
          <summary>شواهد فروشگاه و دلیل پیشنهاد</summary>
          {v.reasons.map((line) => (
            <p key={line}>{line}</p>
          ))}
          <small>
            حداکثر ۱۸۰ مرور در یک سال اخیر، با تمرکز بر موضوع جاری یا آخرین موضوع. در پیگیری می‌توانی مانع را
            اصلاح کنی.
          </small>
          {v.market === 'prices' && (
            <p>
              <FilterLink href="/competitors">بررسی قیمت رقبا</FilterLink>
            </p>
          )}
        </details>
      )}
      {!compact && v.draft && <p>پیشنهاد قابل ویرایش · {v.draft}</p>}
      {v.hints.slice(0, compact ? 1 : undefined).map((h) => (
        <p key={h}>{h}</p>
      ))}
      <div
        style={{
          display: 'flex',
          gap: 12,
          alignItems: 'center',
          flexWrap: 'wrap',
        }}
      >
        <FilterLink className="btn btn-primary" href={v.href}>
          {v.label}
        </FilterLink>
        {compact && <FilterLink href="/growth">مسیر رشد من</FilterLink>}
        {v.support &&
          !compact &&
          (coach ? (
            <FilterLink href="/growth#human">مشورت اختیاری با مربی</FilterLink>
          ) : (
            <FilterLink href="/growth#store-memory">بررسی تجربه‌ها</FilterLink>
          ))}
      </div>
      {!compact && (
        <details>
          <summary>وضعیت پایش خودکار</summary>
          {v.slots === undefined ? (
            <p>هنوز اجرای زمان‌بند ثبت نشده است. در این حالت محاسبه هنگام ورود انجام می‌شود.</p>
          ) : (
            <p>
              در حداکثر هفت روز اخیر، از {v.slots.toLocaleString('fa-IR')} بازه نیم‌ساعته کامل،{' '}
              {(v.scanned ?? 0).toLocaleString('fa-IR')} بازه پایش شده است.{' '}
              {v.slots < 48
                ? 'پس از یک روز درصد پوشش نمایش داده می‌شود.'
                : 'پوشش ' +
                  ((v.scanned ?? 0) / v.slots).toLocaleString('fa-IR', {
                    style: 'percent',
                    maximumFractionDigits: 1,
                  }) +
                  ((v.scanned ?? 0) * 10 > v.slots * 9
                    ? ' · بالاتر از ۹۰ درصد'
                    : ' · زمان‌بند سرور را بررسی کنید.')}
            </p>
          )}
          <small>
            این شاخص فقط اجرای زمان‌بندی را از نخستین پایش می‌سنجد. باز کردن صفحه در آن شمارش نمی‌شود.
          </small>
        </details>
      )}
      {!compact && (
        <small>
          {v.stamp
            ? 'آخرین پایش خودکار · ' +
              new Date(v.stamp).toLocaleTimeString('fa-IR', {
                timeZone: 'Asia/Tehran',
                hour: '2-digit',
                minute: '2-digit',
              })
            : 'محاسبه هنگام ورود'}{' '}
          · پیشنهادها بدون تأیید تو ثبت یا ارسال نمی‌شوند.
        </small>
      )}
    </section>
  );
}
