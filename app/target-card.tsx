import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import type { DailyTarget } from '@/modules/target';
import { fixedCostsAction } from './actions';

/**
 * «هدف امروز» on the home page: one number to sell today so that the month's rent, salaries and bills are covered,
 * a bar for how far today's sales got, and the day the month turned profitable. The arithmetic stays behind a toggle.
 */
export function TargetCard({ t, owner, embedded = false }: { t: DailyTarget; owner: boolean; embedded?: boolean }) {
  // inside the goal card (home): the floor under the profit goal, not a card of its own
  const Wrap = ({ children }: { children: React.ReactNode }) => embedded
    ? <div className="target-sub" aria-labelledby="target-h" role="group"><div style={{ display: 'grid', gap: 8 }}>{children}</div></div>
    : <section className="card target-card" aria-labelledby="target-h"><div className="card-body" style={{ display: 'grid', gap: 8 }}>{children}</div></section>;
  const H = embedded ? 'h3' : 'h2';
  const title = embedded ? 'کف امروز: پوشاندن هزینه‌های ثابت' : '🎯 هدف امروز';
  const aov = t.orders_90 > 0 ? t.revenue_90 / t.orders_90 : null;
  const per100k = t.margin != null ? Math.round(t.margin * 100) : null;
  const form = owner && (
    <form action={fixedCostsAction} className="inline-form">
      <label>هزینه‌های ثابت هر ماه (اجاره، حقوق، قبض‌ها؛ تومان)
        <input name="amount" inputMode="numeric" dir="ltr" defaultValue={t.basis === 'owner' && t.fixed != null ? String(t.fixed) : ''}
          placeholder={t.books_monthly ? String(t.books_monthly) : '۶۰۰۰۰۰۰۰'} style={{ inlineSize: 140 }} />
      </label>
      <button type="submit" className="btn">ذخیره</button>
    </form>
  );

  if (t.fixed == null) {
    return (
      <Wrap>
        <H id="target-h" style={{ margin: 0 }}>{title}</H>
        <p style={{ margin: 0 }}>هزینه‌های ثابت ماهانه را بگویید تا هر روز ببینید چقدر باید بفروشید که ماه سودده شود.</p>
        {form || <p className="muted" style={{ margin: 0 }}>این عدد را مالک فروشگاه وارد می‌کند.</p>}
      </Wrap>
    );
  }

  const target = t.target_today ?? 0;
  const left = Math.max(target - t.today_revenue, 0);
  const pct = target > 0 ? Math.min(100, Math.round((t.today_revenue / target) * 100)) : 100;
  const invoices = aov && left > 0 ? Math.max(1, Math.ceil(left / aov)) : 0;
  return (
    <Wrap>
        <H id="target-h" style={{ margin: 0 }}>{title}</H>
        {t.covered_on ? (
          <p style={{ margin: 0 }}><strong>این ماه از {faDate(t.covered_on)} سودده شد.</strong> هزینه‌های ثابت ماه پوشانده شده؛ سود هر فروش از اینجا برای شماست.</p>
        ) : t.target_today == null ? (
          <p style={{ margin: 0 }}>هنوز فروش کافی ثبت نشده که معلوم شود از هر فروش چقدر سود می‌ماند.</p>
        ) : (
          <>
            <p style={{ margin: 0, fontSize: 17 }}>
              امروز <strong>{toman(target)}</strong> فروش لازم است تا هزینه‌های ثابت این ماه پوشانده شود.
            </p>
            <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={pct} aria-label="پیشرفت امروز">
              <span style={{ inlineSize: `${pct}%` }} />
            </div>
            <p className="muted" style={{ margin: 0 }}>
              {left > 0
                ? `امروز تا الان ${toman(t.today_revenue)} فروختید؛ ${toman(left)} مانده${invoices ? ` (حدود ${faInt(invoices)} فاکتور معمولی)` : ''}.`
                : `امروز ${toman(t.today_revenue)} فروختید؛ هدف امروز رسید. 👏`}
            </p>
          </>
        )}
        <details>
          <summary>این عدد از کجا آمده؟</summary>
          <ul className="muted" style={{ margin: '8px 0 0', paddingInlineStart: 18 }}>
            <li>هزینه‌های ثابت هر ماه: {toman(t.fixed)} ({t.basis === 'owner' ? 'عددی که خودتان وارد کردید' : 'میانگین هزینه‌های ثبت‌شده در دفاتر در ۳ ماه اخیر'}).</li>
            {per100k != null && <li>از هر ۱۰۰ هزار تومان فروش، حدود {faInt(per100k)} هزار تومان سود (پس از قیمت خرید و تخفیف) می‌ماند (۹۰ روز اخیر).</li>}
            <li>سود این ماه تا دیروز: {toman(t.month_profit_before_today)}؛ هنوز {toman(t.still_needed)} تا پوشاندن هزینه‌ها مانده و {faInt(t.days_left)} روز از ماه باقی است.</li>
          </ul>
          {form}
        </details>
    </Wrap>
  );
}
