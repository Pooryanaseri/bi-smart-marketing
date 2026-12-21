import type { Plan } from '@/modules/coaching';
import { parts, measurements } from '@/lib/growth-components';
import { decisions } from '@/lib/coaching.mjs';
export function ComponentFields({ plan }: { plan: Plan }) {
  const rows = parts(plan);
  if (!rows.length) return null;
  return (
    <>
      <h3>مرور جداگانه اقدامات</h3>
      <small>
        برای هر اقدام نتیجه و تصمیم جدا ثبت کن. در برنامه هفتگی، تعداد موارد کامل جایگزین شمارش اولیه می‌شود.
      </small>
      {plan.portfolio && plan.done > 0 && (
        <label>
          <input type="checkbox" name="correctDone" value="yes" /> اگر تعداد کمتر از{' '}
          {plan.done.toLocaleString('fa-IR')} مورد است، اصلاح پیشرفت قبلی را تأیید می‌کنم.
        </label>
      )}
      {rows.map(({ title, key }) => {
        const prefix = 'part_' + key + '_';
        return (
          <div key={key}>
            <b>{title}</b>
            {plan.portfolio && (
              <>
                <label>
                  <input
                    type="checkbox"
                    name={prefix + 'done'}
                    value="yes"
                    defaultChecked={plan.done === plan.target}
                  />{' '}
                  اجرای این مورد کامل شد
                </label>
                <label>
                  تصمیم همین مورد
                  <select name={'decision_' + key} defaultValue="">
                    <option value="">مانند تصمیم کل برنامه</option>
                    {Object.entries(decisions).map(([v, label]) => (
                      <option key={v} value={v}>
                        {label}
                      </option>
                    ))}
                  </select>
                </label>
              </>
            )}
            <label>
              شاهد اجرا یا شرح گروه‌های مقایسه بدون نام اشخاص
              <input name={prefix + 'proof'} maxLength={160} />
            </label>
            <details>
              <summary>برآورد جداگانه سود با گروه مقایسه (اختیاری)</summary>
              {plan.groups?.[key] ? (
                <p>
                  دو گروه از قبل ثبت شده‌اند. سود هر چهار بازه از فاکتورها خوانده می‌شود. فقط هزینه، زمان و
                  شرح اجرای واقعی را وارد کن.
                </p>
              ) : (
                <p>
                  در دو بازه هم‌طول، سود دو گروه هم‌اندازه با روند قبلی مشابه را ثبت کن. تنها تفاوت باید همین
                  اقدام باشد. اگر اقدام دیگری هم روی این گروه‌ها اثر گذاشته، خانه‌ها را خالی بگذار. مبالغ به
                  تومان‌اند.
                </p>
              )}
              {Object.entries(measurements)
                .filter(([id]) => !plan.groups?.[key] || ['cash', 'minutes'].includes(id))
                .map(([id, label]) => (
                  <label key={id}>
                    {label}
                    <input name={prefix + id} dir="ltr" maxLength={22} />
                  </label>
                ))}
              <label>
                <input type="checkbox" name={prefix + 'confirm'} value="yes" /> گروه‌ها جدا، هم‌اندازه و بدون
                اقدام هم‌زمان بودند.
              </label>
              <small>
                تغییر سود گروه اجرا منهای تغییر گروه مقایسه، هزینه و ارزش زمان. برآوردهای مدیر با نتیجه کل یا
                کمپین جمع نمی‌شوند و علت قطعی را ثابت نمی‌کنند.
              </small>
            </details>
          </div>
        );
      })}
    </>
  );
}
