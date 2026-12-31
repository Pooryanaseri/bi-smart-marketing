'use client';
import { Choice } from '../support/choice';
import SolarDate from '../solar-date';
import { useState } from 'react';
import { eligible, risks, modes, type Profile, type Person, type Plan } from '@/modules/support/audience';
import s from './board.module.css';
export default function Form({
  b,
  p,
  pool,
  day,
  review,
  edit,
}: {
  b: Plan;
  p: Profile;
  pool: Person[];
  day: string;
  review: boolean;
  edit: boolean;
}) {
  const metrics = [
    ...new Set([
      b.metric,
      ...{
        reach: ['تعداد مراجعه جدید', 'تعداد درخواست جدید'],
        retain: ['سهم خریداران بازگشتی', 'تعداد خرید دوباره'],
        convert: ['نسبت خرید به مراجعه', 'تعداد خرید موفق'],
        profit: ['سود پس از هزینه اقدام', 'حاشیه سود'],
        revenue: ['درآمد فروش گروه', 'میانگین مبلغ فاکتور', 'تعداد فاکتورها'],
        collect: ['مبلغ وصول‌شده', 'تعداد مطالبات معوق'],
      }[b.goal],
    ]),
  ].filter(Boolean);
  const [selectedMetric, pickMetric] = useState(b.metric);
  const [mode, setMode] = useState(b.mode),
    [risk, setRisk] = useState(b.risk),
    [q, setQ] = useState('');
  const [costType, setCost] = useState(b.costUnknown ? 'unknown' : Number(b.cost) > 0 ? 'paid' : 'free');
  const generic = ['prospect', 'custom'].includes(b.group);
  const members = eligible(
    pool,
    b.group,
    risk,
    p.model !== 'normal' && ['mixed', 'credit'].includes(p.model),
  );
  const [selected, select] = useState(b.ids);
  const visible = members.filter((m) => m.code.includes(q)).slice(0, 100);
  const chosen = members.filter((m) => selected.includes(m.id));
  return (
    <>
      <div className={s.grid}>
        <label>
          مسئله یا فرصت
          <input name="issue" readOnly={!!b.finding || !!b.market} required defaultValue={b.issue} maxLength={500} />
        </label>
        {generic && (
          <label>
            گروه هدف جلسه
            <input name="label" required defaultValue={b.label} placeholder="مثلاً متقاضیان خرید هدیه" />
          </label>
        )}
        <label>
          نوع تأیید
          <select name="mode" value={mode} onChange={(e) => setMode(e.target.value as Plan['mode'])}>
            {Object.entries(modes).map(([v, t]) => (
              <option key={v} value={v} disabled={v === 'period' && generic}>
                {t}
              </option>
            ))}
          </select>
        </label>
        <label>
          نوع اقدام
          <select name="risk" value={risk} onChange={(e) => setRisk(e.target.value as Plan['risk'])}>
            {Object.entries(risks).map(([v, t]) => (
              <option
                key={v}
                value={v}
                disabled={
                  (v === 'price' && p.noDiscount) ||
                  (v === 'contact' && (generic || p.noContact)) ||
                  (b.group === 'late' && ['price', 'spend'].includes(v))
                }
              >
                {t}
              </option>
            ))}
          </select>
        </label>
      </div>
      {!generic && (
        <div className={s.hint}>
          <b>{members.length.toLocaleString('fa-IR')} مشتری واجد شرایط</b>
          <small>
            چک معوق یا برگشتی از پیشنهاد فروش حذف می‌شود. در فروش اقساطی، چک باز و الزام خرید نقدی هم مانع
            است. برای پیام، رضایت و امکان دریافت پیامک بررسی می‌شود.
          </small>
          {mode !== 'period' && (
            <>
              <label>
                پیدا کردن با کد مشتری
                <input value={q} onChange={(e) => setQ(e.target.value)} />
              </label>
              <p>{chosen.length.toLocaleString('fa-IR')} انتخاب شده · نمایش حداکثر ۱۰۰ کد</p>
              {mode === 'batch' && (
                <button type="button" className="btn" onClick={() => select(visible.map((m) => m.id))}>
                  انتخاب همین فهرست
                </button>
              )}
              <button type="button" className="btn" onClick={() => select([])}>
                پاک کردن انتخاب
              </button>
              <div className={s.row} style={{ maxHeight: 155, overflowY: 'auto' }}>
                {visible.map((m) => (
                  <label key={m.id}>
                    <input
                      type="checkbox"
                      checked={selected.includes(m.id)}
                      onChange={(e) =>
                        select(
                          e.target.checked
                            ? mode === 'one'
                              ? [m.id]
                              : [...selected, m.id]
                            : selected.filter((id) => id !== m.id),
                        )
                      }
                    />
                    {m.code}
                  </label>
                ))}
              </div>
              {chosen.map((m) => (
                <input key={m.id} type="hidden" name="member" value={m.id} />
              ))}
            </>
          )}
        </div>
      )}
      <label>
        اقدام پیشنهادی یا جایگزین مربی
        <textarea required rows={3} name="action" maxLength={1000} defaultValue={b.action} />
      </label>
      {risk === 'contact' && (
        <label>
          متن دقیق پیامک برای تأیید
          <textarea required name="message" maxLength={500} defaultValue={b.message} />
        </label>
      )}
      <div className={s.grid}>
        <label>
          مسئول
          <Choice
            name="person"
            items={['مالک', 'مربی', 'صندوق‌دار', 'فروشنده', 'مسئول شیفت']}
            value={b.person}
          />
        </label>
        <label>
          معیار موفقیت
          <select
            value={selectedMetric}
            name={selectedMetric ? 'metric' : undefined}
            onChange={(e) => pickMetric(e.target.value)}
          >
            {metrics.map((m) => (
              <option key={m}>{m}</option>
            ))}
            <option value="">معیار دیگر</option>
          </select>
          {!selectedMetric && <input name="metric" required maxLength={500} placeholder="معیار اختصاصی" />}
        </label>
        <label>
          هزینه مستقیم اقدام
          <select name="costType" value={costType} onChange={(e) => setCost(e.target.value)}>
            <option value="free">بدون هزینه</option>
            <option value="paid">دارای هزینه</option>
            <option value="unknown">هنوز مشخص نیست</option>
          </select>
          <small>
            هزینه اضافه برای اجرای برنامه، مانند چاپ یا پیامک. مبلغ نامشخص باید پیش از تأیید تعیین شود.
          </small>
          {costType === 'paid' && (
            <>
              <select name="costKind" aria-label="نوع هزینه" defaultValue={b.costKind || 'سایر'}>
                {['چاپ', 'پیامک', 'تبلیغات', 'تولید محتوا', 'تخفیف', 'تأمین مالی', 'سایر'].map((k) => (
                  <option key={k}>{k}</option>
                ))}
              </select>
              <input
                name="cost"
                aria-label="هزینه کل به تومان"
                placeholder="مبلغ به تومان"
                required
                inputMode="numeric"
                defaultValue={Number(b.cost) ? b.cost : ''}
              />
            </>
          )}
        </label>
        <label>
          روز اجرا
          <SolarDate name="start" min={day} required defaultValue={b.start} />
        </label>
        {mode === 'period' && (
          <label>
            تا پایان روز
            <SolarDate name="end" min={day} required defaultValue={b.end} />
          </label>
        )}
        <label>
          سقف تعداد در روز
          <input
            name="cap"
            type="number"
            min={1}
            max={500}
            required
            readOnly={mode === 'one'}
            value={mode === 'one' ? 1 : undefined}
            key={mode === 'one' ? 'one' : 'multi'}
            defaultValue={mode === 'one' ? undefined : b.cap}
          />
        </label>
      </div>
      {mode === 'period' && (
        <small>
          فقط بررسی داخلی بدون هزینه، تا ۳۰ روز. هر روز تا سقف تعیین‌شده از ابتدای فهرست واجدان شرایط به ترتیب
          کد انتخاب می‌شوند. امکان تکرار افراد وجود دارد.
        </small>
      )}
      <label>
        توضیح تصمیم یا اصلاح
        <textarea name="note" maxLength={500} />
      </label>
      <div className={s.row}>
        <button className="btn btn-primary" name="op" value="submit">
          {edit ? 'ارسال مجدد برای بررسی' : 'ثبت برای بررسی'}
        </button>
        {review && (
          <>
            <button className="btn btn-primary" name="op" value="approve">
              تأیید با تغییرات فعلی
            </button>
            <button className="btn" name="op" value="info" formNoValidate>
              اطلاعات بیشتر
            </button>
            <button className="btn" name="op" value="rejected" formNoValidate>
              رد با دلیل
            </button>
          </>
        )}
      </div>
    </>
  );
}
