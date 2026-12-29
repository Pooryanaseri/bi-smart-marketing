import SolarDate from '../../solar-date';
import { stages, type Host } from '@/modules/hub/hosts';
import { outlets, type Trial } from '@/modules/hub/routes';
import { faDate, faInt } from '@/lib/format';
import { save } from './actions';
export function Directory({
  list,
  history,
  day,
  readOnly,
}: {
  list: Host[];
  history: Trial[];
  day: string;
  readOnly: boolean;
}) {
  function editor(h?: Host) {
    return readOnly ? null : (
      <form action={save}>
        <input type="hidden" name="op" value="host" />
        <input type="hidden" name="id" value={h?.id ?? ''} />
        {!h && (
          <>
            <label>
              نام عمومی محل یا صفحه
              <input name="outlet" required minLength={2} maxLength={80} />
            </label>
            <label>
              نوع محل
              <select name="route">
                {Object.entries(outlets).map(([v, x]) => (
                  <option key={v} value={v}>
                    {x[0]}
                  </option>
                ))}
              </select>
            </label>
          </>
        )}
        <label>
          وضعیت هماهنگی
          <select name="stage" defaultValue={h?.stage ?? 'candidate'}>
            {Object.entries(stages).map(([v, x]) => (
              <option key={v} value={v}>
                {x}
              </option>
            ))}
          </select>
        </label>
        <label>
          تاریخ پیگیری بعدی
          <SolarDate name="due" defaultValue={h?.due ?? ''} />
        </label>
        <label>
          یادداشت بدون اطلاعات شخصی
          <input name="note" maxLength={160} defaultValue={h?.note ?? ''} />
        </label>
        <button>ذخیره فرصت</button>
      </form>
    );
  }
  return (
    <section id="hosts">
      <h2>فرصت‌های محلی و زمان پیگیری</h2>
      <small>
        برای پیشنهاد روزانه، فقط محل‌هایی را که اجازه داده‌اند انتخاب می‌کنیم. هیچ پیامی خودکار برای میزبان
        ارسال نمی‌شود.
      </small>
      <details>
        <summary>ثبت فرصت جدید</summary>
        {editor()}
      </details>
      {list.map((h) => {
        const rows = history.filter(
          (t) => t.route === h.route && t.outlet.toLowerCase() === h.label.toLowerCase(),
        );
        return (
          <details key={h.id}>
            <summary>
              {h.label} · {stages[h.stage]}{' '}
              {h.due && ' · ' + faDate(h.due) + (h.due <= day ? ' · موعد پیگیری' : '')}
            </summary>
            <p>
              {outlets[h.route][0]} · {faInt(rows.length)} معرفی ·{' '}
              {faInt(rows.reduce((n, x) => n + x.buyers, 0))} خرید اول
            </p>
            {rows.map((t) => (
              <p key={t.id}>
                <a href={'#t' + t.id}>{t.title}</a> ·{' '}
                {t.spend == null
                  ? 'هزینه نامشخص'
                  : faInt(t.spend + (t.creative ?? 0) + (t.credit ?? 0)) + ' تومان هزینه ثبت‌شده'}
              </p>
            ))}
            {h.stage === 'agreed' && !rows.length && (
              <form method="get" action="/acquisition/outreach#start">
                <input type="hidden" name="host" value={h.id} />
                <button>آماده‌سازی برای این محل</button>
              </form>
            )}
            {editor(h)}
          </details>
        );
      })}
    </section>
  );
}
