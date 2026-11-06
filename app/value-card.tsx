import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { faDec, faInt } from '@/lib/format';
import type { GuaranteeStatus, ValueReport } from '@/modules/billing';

/**
 * «اپ خرجش را درآورد؟» (0139), owner only: what the approved actions brought in 30 days, measured against their
 * control groups, next to the subscription's price as the app's operator set it; and where the guarantee stands.
 */
export function ValueCard({ v, g }: { v: ValueReport; g: GuaranteeStatus }) {
  const price = v.price_month;
  const good = v.measured_30 > 0 && price != null && v.profit_30 >= price;
  return (
    <section className={`card value-card${good ? ' good' : ''}`} aria-labelledby="value-h">
      <div className="card-body" style={{ display: 'grid', gap: 6 }}>
        <h2 id="value-h" style={{ margin: 0 }}>💡 اپ خرجش را درآورد؟</h2>
        {v.measured_30 === 0 ? (
          <p style={{ margin: 0 }}>
            هنوز در ۳۰ روز اخیر اقدامی که با گروه مقایسه سنجیده شود تمام نشده است. با تأیید پیشنهادها و کمپین‌ها در همین صفحه، اینجا می‌بینید هر ماه چقدر سود اضافه آوردند.
          </p>
        ) : (
          <p style={{ margin: 0, fontSize: 16 }}>
            ۳۰ روز اخیر، اقدام‌هایی که تأیید کردید <strong>{toman(v.profit_30)}</strong> سود اضافه آوردند
            {price != null ? <> و اشتراک ماهانه {toman(price)} است{v.multiple_30 != null && v.multiple_30 > 0 ? <>؛ یعنی <strong>{faDec(v.multiple_30)} برابر</strong> هزینه‌اش</> : ''}.</> : '.'}
          </p>
        )}
        <p className="muted" style={{ margin: 0 }}>
          «سود اضافه» یعنی سود مشتریانی که پیام گرفتند منهای سود گروه مقایسه‌ای که نگرفتند ({faInt(v.measured_30)} سنجش)؛ خریدی که بدون اپ هم می‌شد حساب نمی‌شود.
          {g.state === 'running' && g.window_end && <> ضمانت بازگشت: تا پایان دوره، اگر سود اضافه به {toman(g.needed)} نرسد، ماه‌های بعد رایگان است. <Link href="/billing#guarantee-h">جزئیات</Link></>}
          {g.state === 'eligible' && <> <Link href="/billing#guarantee-h"><strong>ضمانت شما فعال شد؛ ماه‌های رایگان را بگیرید.</strong></Link></>}
        </p>
      </div>
    </section>
  );
}
