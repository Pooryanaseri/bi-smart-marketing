import Link from 'next/link';
import { approach, acquisitionFirst, modes, type Model, type Pipeline } from '@/modules/acquisition/adaptive';
import { faInt as n, faToman as money } from '@/lib/format';
export function Adaptive({
  m,
  p,
  gap,
  hub = false,
}: {
  m: Model;
  p?: Pipeline;
  gap?: number | null;
  hub?: boolean;
}) {
  const long = acquisitionFirst(m);
  return (
    <details className="card card-body" open={hub || !!p?.due}>
      <summary>
        <strong>مسیر رشد · {modes[m.mode]}</strong> · {m.manual ? 'انتخاب مالک' : 'تشخیص خودکار'}
      </summary>
      <p>
        {p?.due
          ? n(p.due) + ' پیگیری به موعد رسیده است. اول زمان توافق‌شده و مانع خرید را بررسی کن.'
          : approach(m)}
      </p>
      {p && (
        <>
          <p>
            {n(p.open)} فرصت باز · {n(p.ready)} آماده خرید · {n(p.priced)} دارای مبلغ
            {p.face != null && ' · ' + money(p.face)}
          </p>
          {gap != null && (
            <p>
              فاصله تا هدف فروش {money(gap)} · مبلغ پیشنهادهای دارای موعد تا پایان هدف{' '}
              {p.inPeriod == null ? 'ثبت نشده' : money(p.inPeriod)}. فرصت باز از هدف کسر نمی‌شود.
            </p>
          )}
          {p.typical != null && (
            <p>
              میانه بودجه اعلام‌شده برای {n(p.budgets)} متقاضی · {money(p.typical)}. گزینه موجود را در محدوده
              بودجه هر فرد بررسی کن.
            </p>
          )}
          {p.payment > 0 && (
            <p>
              {n(p.payment)} مانع پرداخت{' '}
              {p.receivable != null ? ' · مانده مطالبات ثبت‌شده ' + money(p.receivable) : ''} · قبل از وعده
              اقساط سقف اعتبار را بررسی کن.
            </p>
          )}
          <p>
            آخرین استعلام هر نفر پیش از خرید اول در ۱۸۰ روز اخیر · {n(p.won)} خرید و {n(p.lost)} انصراف یا
            بسته‌شده
            {p.won + p.lost >= 10 &&
              ' · سهم خرید میان موارد تعیین‌تکلیف‌شده ' +
                n(Math.round((100 * p.won) / (p.won + p.lost))) +
                '٪'}
            {p.won >= 3 && p.median != null && ' · میانه زمان تا خرید ' + n(p.median) + ' روز'}
          </p>
        </>
      )}
      <small>
        تا ۳۶۵ روز اخیر · {n(m.buyers)} خریدار شناسایی‌شده · {n(m.orders)} فاکتور{' '}
        {m.ticket != null && ' · میانگین ' + money(m.ticket)}
        {m.thin
          ? ' · سابقه برای برآورد قابل اتکای تکرار خرید کافی نیست.'
          : m.eligible >= 10
            ? ' · از ' +
              n(m.eligible) +
              ' نفر با فرصت مشاهده کامل، ' +
              n(m.repeats) +
              ' نفر در ۹۰ روز برگشتند.'
            : ''}
        {m.mode === 'rare' &&
          ' یادآوری خودکار خرید دوباره تا ' + n(m.cycle) + ' روز پس از خرید پیشنهاد نمی‌شود.'}
      </small>
      <p>
        {hub ? (
          <a href="#leads">پیگیری فرصت‌ها</a>
        ) : (
          <Link href={'/acquisition/hub' + (long ? '#leads' : '#model')}>
            {long ? 'بررسی فرصت‌ها' : 'تنظیم مسیر رشد'}
          </Link>
        )}{' '}
        ·{' '}
        {long ? (
          <Link href="/acquisition/outreach">معرفی و همکاری</Link>
        ) : (
          <Link href="/basket">فروش مکمل</Link>
        )}
      </p>
    </details>
  );
}
