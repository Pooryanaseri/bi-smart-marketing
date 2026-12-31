'use client';
import { Choice } from '../support/choice';
import SolarDate from '../solar-date';
import { useEffect, useState } from 'react';
import { risks, modes, type Profile, type Plan } from '@/modules/support/audience';
import s from './board.module.css';
type Candidate={id:string;code:string;contact:boolean};
export default function Form({
  b,
  p,
  sample, lookup,
  day,
  review,
  edit,
}: {
  b: Plan;
  p: Profile;
  sample: {normal:Candidate[];contact:Candidate[];total:number;reachable:number;initial:Candidate[]};
  lookup:(q:string,contact:boolean)=>Promise<Candidate[]>;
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
  const contact=risk==='contact';
  const total=contact?sample.reachable:sample.total;
  const [selected,select]=useState(sample.initial);
  const [result,setResult]=useState<{key:string;rows:Candidate[];failed?:boolean}>();
  const term=q.trim().slice(0,60);
  const key=String(contact)+term;
  const first=contact?sample.contact:sample.normal;
  const remote=!!term && total>100;
  useEffect(()=>{
    if(!remote) return;
    let active=true;
    const timer=setTimeout(()=>lookup(term,contact).then(rows=>{
      if(active)setResult({key,rows});
    }).catch(()=>{if(active)setResult({key,rows:[],failed:true})}),350);
    return ()=>{active=false;clearTimeout(timer)};
  },[remote,term,key,contact,lookup]);
  const visible=remote?(result?.key===key?result.rows:[]):first.filter(x=>x.code.includes(term));
  const chosen=selected.filter(x=>!contact||x.contact);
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
                  (!!b.market?.reviewOnly && v!=='observe') ||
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
          <b>{total.toLocaleString('fa-IR')} مشتری واجد شرایط</b>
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
              {remote && result?.key!==key && <small>جست‌وجو…</small>}
              {remote && result?.key===key && result.failed && <small role="alert">جست‌وجو انجام نشد. دوباره تلاش کنید.</small>}
              <p>{chosen.length.toLocaleString('fa-IR')} انتخاب شده · نمایش حداکثر ۱۰۰ کد</p>
              {mode === 'batch' && (
                <button type="button" className="btn" onClick={() => select(visible)}>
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
                      checked={chosen.some(x=>x.id===m.id)}
                      onChange={(e) =>
                        select(
                          e.target.checked
                            ? mode === 'one'
                              ? [m]
                              : [...selected, m]
                            : selected.filter((x) => x.id !== m.id),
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
