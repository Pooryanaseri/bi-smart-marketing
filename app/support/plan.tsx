import Link from 'next/link';
import { specialty, observation, advice } from '@/modules/support/cycle';
import { decisions, methods, proofs, causes, obstacle } from '@/modules/support/cycle';
import { switchStoreAction } from './actions';
import { questions, kit, paths, checks } from '@/modules/support/start';
import { barriers } from '@/modules/acquisition/launch';
import { work, type Road } from '@/modules/support/road';
import { faToman as money, faInt as n, faDate } from '@/lib/format';
import { Copy } from './session-fields';

export function Plan({ r, owner = false, store }: { r: Road; owner?: boolean; store?: string }) {
  const s = r.f.session;
  if (!s) return null;
  const a = s.answers,
    g = r.f.trial,
    p = g && !g.expired ? paths(a, g) : null,
    last = r.last?.meetingId === s.id ? r.last : null,
    task = last?.task ?? r.next,
    metric = observation(task, a) ?? work[task][2];
  const [destination, label] = specialty(a);
  const [path, title] =
    !owner && destination === '/team'
      ? ['/support', 'پیگیری اجرای تیم در میز پشتیبان']
      : !owner && destination === '/acquisition/hub'
        ? ['/inquiries', 'پیگیری درخواست‌های مشتریان']
        : [destination, label];
  const horizon =
    last &&
    new Date(Date.parse(last.since) + 86400000 * Math.max(last.reviewDays ?? 7, a.cycle ?? 0))
      .toISOString()
      .slice(0, 10);

  const msg = kit(a, r.next);
  const missing = [
    !a.audience && 'مشتری هدف',
    !a.advantage && 'دلیل انتخاب فروشگاه',
    !a.responsible && 'مسئول اجرا',
    !a.source && 'روش ثبت فروش',
    a.visits == null && 'مراجعه',
    a.purchases == null && 'خرید',
    a.slow && !a.cycle && 'زمان تصمیم',
  ].filter(Boolean);
  return (
    <>
      {a.outcome && <p>خواسته مالک · {a.outcome}</p>}
      <p>
        <strong>
          {last ? 'نشانه پس از واگذاری' : 'نشانه مورد انتظار'} · {metric}
          {last ? ' · ' + n(r.evidence) : ''}
        </strong>
      </p>
      {last && (
        <details className="home-more">
          <summary>اجرا و فروش در بازه بررسی</summary>
          <p>
            اجرا · {!last.result ? 'در انتظار نتیجه' : last.result === 'done' ? 'انجام شد' : 'متوقف شد'}{' '}
            {last.confirmed ? '· نشانه را مجری تأیید کرد' : ''}
          </p>
          <p>
            از {faDate(last.since)} برای {n(last.reviewDays ?? 7)} روز · {last.branchScope || 'کل فروشگاه'}
          </p>
          <p>
            {r.f.observedRevenue == null
              ? 'هنوز فاکتور معتبر در این بازه ثبت نشده'
              : n(r.f.afterSales) + ' فاکتور · ' + money(r.f.observedRevenue)}
          </p>
          <small>
            فروش مشاهده‌شده در این بازه، اثر قطعی اقدام را نشان نمی‌دهد. امتیاز جلسه نیز جداگانه محاسبه
            می‌شود.
          </small>
        </details>
      )}
      {r.decision && (
        <p>
          تصمیم پیشنهادی · {decisions[r.decision]} · {advice[r.decision]}
        </p>
      )}
      <small>
        مرور اجرا · {faDate(last?.reviewDay ?? s.reviewDay)} ·{' '}
        {a.responsible || 'مسئول را با فروشگاه مشخص کنید'}
      </small>
      {last && (
        <p>
          شروع اجرا · {faDate(last.since)}
          {r.f.visit?.active ? ' · موعد مشتری ' + faDate(r.f.visit.due) : ''}
          {horizon
            ? ' · مرور تجاری ' +
              faDate(r.f.visit?.active && r.f.visit.due > horizon ? r.f.visit.due : horizon)
            : ''}
        </p>
      )}
      {r.f.visit?.state === 'sold' && (
        <p>{r.f.visit.matched ? 'خرید با فاکتور معتبر ثبت شد' : 'اعتبار فاکتور را بررسی کنید'}</p>
      )}
      {a.branchScope && (
        <p>
          شعبه {a.branchScope} · فقط فاکتورهای صندوق متصل{' '}
          {r.f.branchCompare && (
            <>
              · از روز جلسه {n(r.f.branchCompare.current)}، دوره هم‌طول قبلی {n(r.f.branchCompare.prior)} ·
              این مقایسه اثر قطعی اقدام را نشان نمی‌دهد.
            </>
          )}
        </p>
      )}
      {!owner && a.guided && (
        <>
          {a.distinction && (
            <p>
              احتمال دیگر · {causes[a.alternative]} · {a.distinction}
            </p>
          )}
          {a.moneyNote && <p>هزینه و توان تحویل · {a.moneyNote}</p>}
        </>
      )}
      {owner ? (
        <Link href={path}>{title}</Link>
      ) : path === '/support' ? (
        <a href={'#work-' + store}>{title}</a>
      ) : (
        store && (
          <form action={switchStoreAction}>
            <input type="hidden" name="seller" value={store} />
            <button className="btn" name="destination" value={path}>
              {title}
            </button>
          </form>
        )
      )}
      {a.confirmed && a.action !== 'none' && (
        <p>
          توافق · {methods[a.action]} · {a.test}
        </p>
      )}
      {!owner && !last && a.version93 && <p>{obstacle(a, r.next) || 'توافق ثبت شده است.'}</p>}
      {!last && s.age >= (a.reviewDays ?? 7) && <p>موعد مرور رسیده است. علت شروع نشدن کار را بررسی کنید.</p>}
      {s.state && (
        <p>وضعیت ثبت · {s.state === 'unverified' ? 'نامشخص، نیازمند بررسی صندوق' : checks[s.state]}</p>
      )}
      {s.conflict && (
        <p className="notice">
          برداشت جلسه و شواهد یکسان نیستند. پیش از هزینه‌کرد، یک نوبت مراجعه و خرید را بررسی کنید.
        </p>
      )}
      {s.priceOnly && (
        <p>مبلغ فروش اقلام مشترک بالا رفته ولی مقدار رشد نکرده است. سود و تعداد خرید را بررسی کنید.</p>
      )}
      {p && (
        <details>
          <summary>از چه راهی به هدف برسیم؟</summary>
          {p.need != null ? (
            <p>فاصله با فروش معمول دوره {money(p.need)}</p>
          ) : (
            <p>هنوز مبنایی برای ادعای رشد نداریم.</p>
          )}
          {p.orders != null && (
            <p>
              با همین میانگین، {n(p.orders)} خرید در دوره لازم است.
              {p.extra != null && p.extra > 0 ? ' یعنی ' + n(p.extra) + ' خرید بیشتر.' : ''}
            </p>
          )}
          {p.daily != null && !a.slow && (
            <p>به طور میانگین روز کاری {p.daily.toLocaleString('fa-IR')} خرید اضافه.</p>
          )}
          {p.basket != null && <p>اگر تعداد خرید ثابت بماند، میانگین لازم هر خرید {money(p.basket)} است.</p>}
          {p.attainable === false ? (
            <p>
              حتی اگر همه مراجعه‌کنندگان بخرند، با این مبلغ خرید به هدف نمی‌رسید. مبلغ سبد، مراجعه یا هدف را
              تغییر دهید.
            </p>
          ) : (
            p.conversion != null && (
              <p>
                با همین تعداد مراجعه و میانگین خرید، باید حدود {n(p.conversion)} درصد مراجعه‌ها به خرید برسد.
              </p>
            )
          )}
          {p.requiredVisits != null && p.requiredVisits > 0 && (
            <p>اگر نرخ تبدیل ثابت بماند حدود {n(p.requiredVisits)} مراجعه بیشتر در دوره لازم است.</p>
          )}
          <small>این راه‌ها جایگزین یکدیگرند. ارقام را با هم جمع نکنید. داده‌های جلسه تقریبی‌اند.</small>
        </details>
      )}
      <details>
        <summary>
          خلاصه برنامه از {faDate(s.firstDay)} · {n(s.meetings)} جلسه
        </summary>
        <p>
          {n(s.totalOrders)} فروش · {n(s.totalMatched)} فاکتور مرتبط با درخواست · {money(s.totalLinked)} مبلغ
          مرتبط · {n(s.pending)} درخواست باز
        </p>
        <small>هر فاکتور مرتبط یک بار شمرده می‌شود. این مبلغ، اثر قطعی برنامه نیست.</small>
        <p>
          معیار کار · {metric} · مسئول {a.responsible || 'هنوز مشخص نشده'}
        </p>
        {!owner && (
          <>
            <p>
              مشاهده پشتیبان · {barriers[a.coach] ?? 'نامشخص'} | نشانه عددی ·{' '}
              {barriers[a.evidence] ?? 'نامشخص'}
            </p>
            {a.branch && <p>محل اجرا · {a.branch}</p>}
            {a.constraint && <p>منابع · {a.constraint}</p>}
            {a.comparison && <p>مبنای مقایسه · {a.comparison}</p>}
            {a.concern && <p>دغدغه · {a.concern}</p>}
            {a.cause && (
              <p>
                فرضیه · {causes[a.cause]} · {proofs[a.proof]} · {a.example} {a.reason}
              </p>
            )}
            {a.changed && <p>تغییر روش · {a.changed}</p>}
            {a.learning && <p>درس جلسه قبل · {a.learning}</p>}
            {missing.length > 0 && <p>در مرور بعد تکمیل کن · {missing.join('، ')}</p>}
            {a.detail && (
              <p>
                {questions[a.model]} · {a.detail}
              </p>
            )}
            {a.need && <p>نیاز اصلی · {a.need}</p>}
            {a.competitor && <p>گزینه جایگزین مشتری · {a.competitor}</p>}
            {a.stockLimit && <p>محدودیت عرضه · {a.stockLimit}</p>}
            {a.peak && <p>زمان مناسب اجرا · {a.peak}</p>}
            {a.source && <p>روش ثبت · {a.source}</p>}
            {a.evidenceSource && <p>مبنای اعداد · {a.evidenceSource}</p>}
            {a.failed && <p>قبل از تکرار این روش بررسی کن · {a.failed}</p>}
            {a.worked && <p>روش موفق قبلی · {a.worked}</p>}
            {a.restriction && <p>محدودیت اجرا · {a.restriction}</p>}
          </>
        )}
      </details>
      {!owner && msg && (
        <details>
          <summary>ابزار اجرای {work[r.next][0]}</summary>
          <p>
            برای {a.audience || 'مشتری هدف'} · {a.product} · {a.responsible || 'تیم فروش'}
          </p>
          <p>
            یک عکس واقعی از {a.product} بگیر.{' '}
            {a.channel === 'web'
              ? 'در استوری، روش سفارش را کنار عکس بگذار.'
              : a.channel === 'referral'
                ? 'متن معرفی را در اختیار همکار قرار بده.'
                : 'نمونه و روش سفارش را کنار صندوق بگذار.'}
          </p>
          <Copy key={s.id + msg} message={msg} path={s.link} store={s.store} product={a.product} />
          <p>
            پیش از انتشار، قیمت، موجودی و شرایط را تأیید کن. هزینه، تخفیف و انتشار عمومی با اجازه مالک است.
          </p>

          {store && (
            <form action={switchStoreAction} className="inline-form">
              <input type="hidden" name="seller" value={store} />
              <button className="btn" name="destination" value="/content">
                ساخت محتوا
              </button>
              <button className="btn" name="destination" value="/acquisition/hub">
                پیگیری همین فروشگاه
              </button>
            </form>
          )}
        </details>
      )}
    </>
  );
}
