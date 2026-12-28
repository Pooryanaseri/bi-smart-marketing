'use client';
import { draft, strategies, type Issue } from '@/modules/studio/brief';
import { useRouter } from 'next/navigation';
import Link from 'next/link';
import { useEffect, useRef, useState } from 'react';
import {
  generate,
  calendar,
  angles,
  media,
  voices,
  amount,
  type Intent,
  type Medium,
  type Product,
  type Voice,
  type Slide,
} from '@/modules/studio/copy';
import { paint, looks, colors, picture, type Art } from './art';
import { approve, cancel } from './actions';
import css from './studio.module.css';

type Entry = {
  id: string;
  channel: Medium;
  state: string;
  due: string;
  caption: string;
  destination: string;
  receipt: string | null;
};
type Props = {
  signal: { issue: Issue; reason: string; category: string | null };
  initialPage: string;
  audience: string;
  pages: {
    id: string;
    brief: string | null;
    occasion?: string | null;
    focus_product: string | null;
    title: string;
    channel: string;
    category: string;
    winner: string | null;
  }[];
  store: string;
  day: string;
  products: Product[];
  initial: string;
  event: { title: string; date: string } | null;
  code: string | null;
  history: Entry[];
  enabled: boolean;
  targets: Partial<Record<Medium, string>>;
};
const labels = { post: 'پست', story: 'استوری', square: 'مربع' };
const states: Record<string, string> = {
  queued: 'در صف',
  sending: 'در حال ارسال',
  sent: 'منتشر شد',
  cancelled: 'لغو شد',
  review: 'متوقف شد · کالا، مجوز، زمان یا اتصال را بررسی کنید',
  rejected: 'ناموفق · اتصال و دسترسی را بررسی کنید',
  unknown: 'نتیجه نامعلوم · پیش از تکرار کانال را ببینید',
};
const palettes = { jade: 'یشمی', berry: 'آلبالویی', blue: 'لاجوردی', ink: 'زغالی' };
const num = (n: number) => n.toLocaleString('fa-IR');
const keys = <T extends string>(o: Record<T, unknown>) => Object.keys(o) as T[];
function choice<T extends string>(
  label: string,
  options: Record<T, string>,
  value: T,
  change: (k: T) => void,
) {
  return (
    <label>
      {label}
      <select value={value} onChange={(e) => change(e.target.value as T)}>
        {keys(options).map((k) => (
          <option key={k} value={k}>
            {options[k]}
          </option>
        ))}
      </select>
    </label>
  );
}
function buttons<T extends string>(options: Record<T, string>, value: T, change: (k: T) => void) {
  return (
    <div className={css.tabs}>
      {keys(options).map((k) => (
        <button key={k} aria-pressed={value === k} onClick={() => change(k)}>
          {options[k]}
        </button>
      ))}
    </div>
  );
}
function encode(canvas: HTMLCanvasElement) {
  return new Promise<Blob>((resolve, reject) =>
    canvas.toBlob((b) => (b ? resolve(b) : reject(Error())), 'image/jpeg', 0.94),
  );
}
export default function Studio({
  signal,
  initialPage,
  audience,
  pages,
  store,
  day,
  products,
  initial,
  event,
  code,
  history,
  enabled,
  targets,
}: Props) {
  const router = useRouter();
  const linked = pages.find((x) => x.id === initialPage);
  const [issue, setIssue] = useState<Issue>(
    linked?.brief && Object.hasOwn(strategies, linked.brief) ? (linked.brief as Issue) : signal.issue,
  );
  const [paired, pair] = useState(false);
  const [feature, describe] = useState(''),
    [mini, collapse] = useState(false);
  const preview = useRef<HTMLElement>(null);
  useEffect(() => {
    const listener = new IntersectionObserver(([entry]) =>
      collapse(!entry.isIntersecting && entry.boundingClientRect.bottom < 0),
    );
    listener.observe(preview.current!);
    return () => listener.disconnect();
  }, []);
  const [p, select] = useState<Product>(
    products.find((x) => x.id === initial) ??
      products.find(
        (x) => signal.category && x.category === signal.category && Number(x.stock) > 0 && x.price > 0,
      ) ??
      products[0] ?? { name: 'نام کالا', id: '', category: '', price: 0, stock: null, sold: 0 },
  );
  const [medium, channel] = useState<Medium>(linked?.channel === 'telegram' ? 'telegram' : 'instagram'),
    [intent, angle] = useState<Intent>('discover'),
    [voice, tone] = useState<Voice>('warm');
  const [brand, rename] = useState(store),
    [occasion, setEvent] = useState(event?.title ?? ''),
    [show, toggle] = useState(false),
    [variant, switchText] = useState(0);
  const [format, size] = useState<Art['format']>('post'),
    [look, style] = useState<Art['look']>('arc'),
    [palette, color] = useState<Art['palette']>('jade');
  const [photo, upload] = useState<Art['photo']>(null),
    [logo, mark] = useState<Art['logo']>(null),
    [crop, position] = useState({ zoom: 100, x: 50, y: 50 });
  const [index, frame] = useState(0),
    [changes, edit] = useState<Record<number, Partial<Slide>>>({}),
    [custom, write] = useState<string | null>(null);
  const [notice, say] = useState(''),
    [origin, base] = useState(''),
    [due, schedule] = useState(''),
    [nonce, confirmPost] = useState(''),
    [busy, wait] = useState(false),
    [rendered, status] = useState('loading'),
    [search, filter] = useState('');
  useEffect(() => {
    if (!notice) return;
    const t = setTimeout(() => say(''), 5500);
    return () => clearTimeout(t);
  }, [notice]);
  const canvas = useRef<HTMLCanvasElement>(null),
    uploads = useRef({ logo: 0, photo: 0 });
  const story = format === 'story',
    i = story ? index : 0;
  const { slides, caption, price, hashtags, reply } = generate(
    p,
    brand,
    medium,
    intent,
    voice,
    occasion,
    show,
    variant,
    feature,
  );
  const [reader, setReader] = useState(audience);
  const [campaign, setCampaign] = useState(initialPage);
  const compatible = pages.filter(
    (x) =>
      (!x.focus_product || x.focus_product === p.id) &&
      (!x.category || x.category === p.category) &&
      (x.channel === (['instagram', 'telegram'].includes(medium) ? medium : 'other') ||
        (x.id === initialPage && ['offline', 'organic_search'].includes(x.channel))),
  );
  const selected = compatible.find((x) => x.id === campaign);
  const slide = { ...slides[i], ...changes[i] },
    text = custom ?? caption;
  const destination = targets[medium];
  const url =
    code && origin
      ? selected
        ? origin + '/join/' + encodeURIComponent(code) + '?p=' + selected.id
        : origin +
          '/s/' +
          encodeURIComponent(code) +
          '?via=' +
          (['instagram', 'telegram'].includes(medium) ? medium : 'other')
      : '';
  const brief = draft(
    issue,
    p,
    products,
    medium,
    [selected?.occasion ? 'برای ' + selected.occasion : '', feature].filter(Boolean).join(' · '),
    !!variant,
  );
  function applyBrief(storyMode: boolean) {
    if (!brief) return;
    change(() => {
      write(brief.caption);
      pair(!!brief.pair);
      size(storyMode ? 'story' : 'post');
      style(issue === 'compare' ? 'page' : issue === 'attention' ? 'medallion' : 'arc');
      color(issue === 'trust' ? 'blue' : issue === 'attention' ? 'berry' : 'jade');
      toggle(false);
      edit(Object.fromEntries(brief.slides.map((s, k) => [k, s])));
    });
  }
  const week = calendar(products, day, event);
  const config = {
    ...slide,
    format,
    look,
    palette,
    brand,
    price: i === 1 ? '' : price,
    series: story ? i + 1 : 0,
    ...crop,
  };
  const signature = JSON.stringify(config);
  useEffect(() => base(window.location.origin), []);
  useEffect(() => {
    let active = true;
    status('loading');
    const temp = document.createElement('canvas');
    paint(temp, { ...JSON.parse(signature), photo, logo })
      .then((ok) => {
        if (!active || !canvas.current) return;
        const target = canvas.current;
        target.width = temp.width;
        target.height = temp.height;
        target.getContext('2d')!.drawImage(temp, 0, 0);
        status(ok ? 'ok' : 'long');
      })
      .catch(() => {
        if (active) status('error');
      });
    return () => {
      active = false;
    };
  }, [signature, photo, logo]);
  useEffect(() => {
    confirmPost('');
    say('');
  }, [signature, photo, logo, text, medium, due, destination, p]);
  function change(fn: () => void) {
    if (
      (custom !== null || Object.keys(changes).length) &&
      !window.confirm('متن‌های ویرایش‌شده با پیشنهاد تازه جایگزین شوند؟')
    )
      return;
    pair(false);
    write(null);
    edit({});
    frame(0);
    fn();
  }
  function choose(q: Product, k: Intent) {
    change(() => {
      if (q.id !== p.id) {
        uploads.current.photo++;
        describe('');
        upload(null);
        position({ zoom: 100, x: 50, y: 50 });
      }
      select(q);
      angle(k);
      filter('');
      toggle(false);
    });
  }
  async function load(file: File | undefined, key: 'logo' | 'photo') {
    const n = ++uploads.current[key];
    try {
      const img = file ? await picture(file) : null;
      if (uploads.current[key] !== n) return;
      if (key === 'logo') mark(img);
      else {
        upload(img);
        position({ zoom: 100, x: 50, y: 50 });
      }
    } catch {
      say('عکس را با پسوند JPG، PNG یا WebP تا ۱۲ مگابایت و ۴۰ میلیون پیکسل انتخاب کنید.');
    }
  }
  async function copy(t: string) {
    try {
      await navigator.clipboard.writeText(t);
      say('کپی شد.');
    } catch {
      window.prompt('این متن را کپی کنید', t);
    }
  }
  async function save(share: boolean) {
    try {
      const file = new File(
        [await encode(canvas.current!)],
        story ? 'kimia-story-' + (i + 1) + '.jpg' : 'kimia-' + format + '.jpg',
        { type: 'image/jpeg' },
      );
      if (share && navigator.canShare?.({ files: [file] })) {
        await navigator.share({ files: [file], text: story ? '' : text });
        return;
      }
      const a = document.createElement('a');
      a.href = URL.createObjectURL(file);
      a.download = file.name;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 30000);
      say(share ? 'مرورگر امکان اشتراک مستقیم ندارد. فایل را ذخیره و متن را کپی کنید.' : 'فایل آماده شد.');
    } catch (e) {
      if ((e as Error).name !== 'AbortError') say('دریافت تصویر انجام نشد. دوباره امتحان کنید.');
    }
  }
  const ready = rendered === 'ok' && !!brand.trim() && !!slide.headline.trim() && !!slide.cta.trim();
  const valid =
    !paired &&
    (!selected || !['offline', 'organic_search'].includes(selected.channel)) &&
    !!destination &&
    ready &&
    !!text.trim() &&
    text.length <= 1000 &&
    !story &&
    !!p.id &&
    !!p.stock &&
    p.stock > 0;
  async function queue() {
    if (!nonce || !valid || busy) return;
    wait(true);
    try {
      const data = new FormData();
      for (const [k, v] of Object.entries({
        approved: 'yes',
        channel: medium,
        destination,
        nonce,
        id: p.id,
        name: p.name,
        price: String(p.price),
        caption: text,
        due,
      }))
        data.set(k, v);
      data.set('image', await encode(canvas.current!), 'post.jpg');
      const ok = await approve(data);
      say(
        ok
          ? 'در صف قرار گرفت. وضعیت را در سابقه ببینید.'
          : 'ثبت نشد. سابقه، زمان، موجودی، قیمت و تنظیمات را بررسی کنید.',
      );
      if (ok) confirmPost('');
    } catch {
      say('نتیجه روشن نیست. ابتدا سابقه را تازه کنید.');
    } finally {
      wait(false);
    }
  }
  const filtered = products.filter(
    (q) => q.id === p.id || [q.name, q.category].join(' ').includes(search.trim()),
  );
  return (
    <main className={'shell ' + css.root}>
      <header className={css.heading}>
        <div>
          <Link href="/content">محتوای هفته ‹</Link>
          <h1>استودیوی محتوا</h1>
        </div>
        <Link href="/acquisition/plan">برنامه جذب مشتری</Link>
      </header>
      <details className="home-more"><summary>پیشنهاد بر اساس رفتار مشتری</summary><section className={css.box}>
        <h2>پیشنهاد بر اساس رفتار مشتری</h2>
        <p>
          {signal.reason} {strategies[signal.issue][1]}.
        </p>
        <small>
          براساس ۳۰ روز بازدید و ۳۰ روز استعلام با فرصت کامل هفت‌روزه در کل فروشگاه. این آمار مربوط به یک
          کالای خاص نیست.
        </small>
        {choice(
          'موضوع پیش‌نویس',
          Object.fromEntries(keys(strategies).map((k) => [k, strategies[k][0]])) as Record<Issue, string>,
          issue,
          setIssue,
        )}
        <p>
          کالا · {p.name} · معیار نتیجه · {strategies[issue][2]}
        </p>
        {brief ? (
          <>
            <p>
              {brief.title} · {brief.body}
              {selected?.occasion && <strong> · {selected.occasion}</strong>}
            </p>
            <div className={css.row}>
              <button className={css.main} onClick={() => applyBrief(false)}>
                ساخت پست و متن
              </button>
              <button onClick={() => applyBrief(true)}>ساخت سه قاب استوری</button>
            </div>
            {paired && (
              <small>
                دو کالا در این متن هستند. قبل از انتشار دستی، قیمت و موجودی هر دو را بررسی کن. انتشار زمان‌دار
                این نسخه خاموش است.
              </small>
            )}
          </>
        ) : (
          <p>برای ساخت پیشنهاد، یک کالای موجود و قیمت‌دار انتخاب کن.</p>
        )}
        <Link href={'/acquisition/outreach?product=' + p.id + '&issue=' + issue}>
          ساخت پیوند اختصاصی و سنجش خرید اول
        </Link>
      </section></details>
      <details className={css.box}>
        <summary>پیشنهاد ۷ روز آینده · براساس موجودی و فروش ۳۰ روز گذشته</summary>
        <p>کالاهای موجود به ترتیب تعداد فاکتور، سپس نام کالا. انتخاب هر روز فقط طرح را می‌سازد.</p>
        <div className={css.days}>
          {week.map(({ day: d, intent: k, product: q }) => (
            <button key={d} disabled={!q} onClick={() => q && choose(q, k)}>
              <small>
                {new Date(d).toLocaleDateString('fa-IR', {
                  weekday: 'long',
                  day: 'numeric',
                  month: 'short',
                  timeZone: 'UTC',
                })}
              </small>
              <strong>{angles[k]}</strong>
              {q?.name ?? 'موجودی ثبت نشده'}
            </button>
          ))}
        </div>
      </details>
      <div className={css.grid}>
        <section ref={preview} className={css.preview}>
          {buttons(labels, format, (k) => {
            size(k);
            frame(0);
          })}
          <div className={css.mat}>
            <canvas
              ref={canvas}
              aria-label={[brand, slide.headline, slide.body, slide.cta, config.price].join('، ')}
            />
          </div>
          {story &&
            buttons(
              { '0': '۱ · شروع', '1': '۲ · نکته', '2': '۳ · دعوت' },
              String(i) as '0' | '1' | '2',
              (k) => frame(Number(k)),
            )}
          {rendered === 'long' ? (
            <p role="alert">متن در قاب جا نمی‌شود. عنوان، نام یا نوشته را کوتاه کنید.</p>
          ) : rendered === 'error' ? (
            <p role="alert">ساخت تصویر ممکن نشد. بارگذاری قلم‌ها را بررسی کنید.</p>
          ) : !ready && rendered === 'ok' ? (
            <p>نام، عنوان و دعوت را وارد کنید.</p>
          ) : null}
          <div className={css.row}>
            <button className={css.main} disabled={!ready} onClick={() => save(false)}>
              دریافت {story ? 'اسلاید ' + num(i + 1) : 'تصویر'}
            </button>
            <button disabled={!ready} onClick={() => save(true)}>
              اشتراک‌گذاری
            </button>
          </div>
          <small>
            {story ? 'هر سه اسلاید را به ترتیب ذخیره کنید.' : 'پیش‌نمایش'} ·{' '}
            {format === 'square' ? '۱۰۸۰ × ۱۰۸۰' : story ? '۱۰۸۰ × ۱۹۲۰' : '۱۰۸۰ × ۱۳۵۰'} پیکسل
          </small>
        </section>
        <div className={css.stack}>
          {mini && (
            <button className={css.jump} onClick={() => preview.current?.scrollIntoView({ block: 'center' })}>
              ↑ دیدن طرح
            </button>
          )}
          <section className={css.box}>
            <h2>۱ · موضوع و مخاطب</h2>
            {products.length > 12 && (
              <input
                aria-label="جست‌وجوی کالا"
                placeholder="جست‌وجو در نام یا گروه"
                value={search}
                onChange={(e) => filter(e.target.value)}
              />
            )}
            {products.length ? (
              <label>
                کالا
                <select
                  value={p.id}
                  onChange={(e) =>
                    choose(
                      products.find((q) => q.id === e.target.value)!,
                      intent,
                    )
                  }
                >
                  {filtered.map((q) => (
                    <option key={q.id} value={q.id}>
                      {q.name}
                    </option>
                  ))}
                </select>
              </label>
            ) : (
              <label>
                نام کالا · پیش‌نویس دستی
                <input value={p.name} onChange={(e) => select({ ...p, name: e.target.value })} />
              </label>
            )}
            <small>
              {p.stock === null
                ? 'موجودی نامشخص'
                : p.stock <= 0
                  ? 'ناموجود · فقط پیگیری موجودی'
                  : 'موجودی ' + num(p.stock)}{' '}
              · {num(p.sold)} فاکتور در ۳۰ روز
            </small>
            <label>
              ویژگی واقعی کالا · اختیاری
              <input
                maxLength={70}
                value={feature}
                onChange={(e) => describe(e.target.value)}
                placeholder="مثلاً طول زنجیر ۴۵ سانتی‌متر"
              />
            </label>
            <div className={css.pair}>
              {choice('رسانه', media, medium, (k) => change(() => channel(k)))}
              {choice('هدف', angles, intent, (k) => change(() => angle(k)))}
            </div>
            {intent === 'event' && (
              <label>
                مناسبت
                <input value={occasion} onChange={(e) => setEvent(e.target.value)} />
              </label>
            )}
            {p.price > 0 && (p.stock ?? 1) > 0 && (
              <label className={css.check}>
                <input type="checkbox" checked={show} onChange={() => change(() => toggle(!show))} />
                درج قیمت ثبت‌شده · {amount(p.price)}
              </label>
            )}
          </section>
          <details className="home-more"><summary>۲ · هویت و تصویر</summary><section className={css.box}>
            <h2>۲ · هویت و تصویر</h2>
            {buttons(looks, look, style)}
            <div className={css.row}>
              {keys(colors).map((k) => (
                <button
                  key={k}
                  title={palettes[k]}
                  aria-label={palettes[k]}
                  aria-pressed={palette === k}
                  style={{ background: colors[k][0], color: colors[k][1] }}
                  onClick={() => color(k)}
                >
                  {palette === k ? '✓ ' : ''}
                  {palettes[k]}
                </button>
              ))}
            </div>
            <label>
              نام روی طرح
              <input value={brand} maxLength={70} onChange={(e) => rename(e.target.value)} />
            </label>
            {(['photo', 'logo'] as const).map((key) => (
              <div key={key} className={css.row}>
                <label>
                  {key === 'photo' ? 'عکس واقعی کالا' : 'نشان فروشگاه'}
                  <input
                    type="file"
                    accept="image/jpeg,image/png,image/webp"
                    onChange={(e) => {
                      const f = e.target.files?.[0];
                      if (f) void load(f, key);
                      e.target.value = '';
                    }}
                  />
                </label>
                {(key === 'photo' ? photo : logo) && (
                  <button onClick={() => load(undefined, key)}>حذف</button>
                )}
              </div>
            ))}
            {photo ? (
              (['zoom', 'x', 'y'] as const).map((k) => (
                <label key={k}>
                  {{ zoom: 'بزرگ‌نمایی', x: 'جابه‌جایی افقی', y: 'جابه‌جایی عمودی' }[k]}
                  <input
                    type="range"
                    dir="ltr"
                    min={k === 'zoom' ? 100 : 0}
                    max={k === 'zoom' ? 300 : 100}
                    value={crop[k]}
                    onChange={(e) => position({ ...crop, [k]: +e.target.value })}
                  />
                </label>
              ))
            ) : (
              <small>بدون عکس، طرح تزئینی ساخته می‌شود. عکس اصلی در مرورگر می‌ماند.</small>
            )}
          </section></details>
          <section className={css.box}>
            <h2>۳ · نوشتهٔ {story ? 'اسلاید ' + num(i + 1) : 'تصویر'}</h2>
            {keys(slide).map((k) => (
              <label key={k}>
                {{ headline: 'عنوان', body: 'توضیح', cta: 'دعوت به اقدام' }[k]}
                <input
                  value={slide[k]}
                  onChange={(e) => edit({ ...changes, [i]: { ...changes[i], [k]: e.target.value } })}
                />
              </label>
            ))}
            {custom !== null && (
              <small>متن همراه را دستی ویرایش کرده‌اید. تغییرات مشخصات کالا را در آن بازبینی کنید.</small>
            )}
            <h2>متن همراه · {media[medium]}</h2>
            {buttons(voices, voice, (k) => change(() => tone(k)))}
            <textarea aria-label="متن همراه" rows={7} value={text} onChange={(e) => write(e.target.value)} />
            <small>
              {num(text.length)} نویسه {medium === 'sms' ? '· فقط متن را در بخش پیامک استفاده کنید.' : ''}
            </small>
            <div className={css.row}>
              <button className={css.main} onClick={() => copy(text)}>
                کپی متن
              </button>
              <button onClick={() => change(() => switchText(variant ? 0 : 1))}>بازسازی متن‌ها</button>
              {medium === 'instagram' && (
                <button disabled={text.includes(hashtags)} onClick={() => write(text + '\n\n' + hashtags)}>
                  افزودن هشتگ
                </button>
              )}
            </div>
            <label>
              این متن برای چه کسی است؟
              <input
                value={reader}
                maxLength={100}
                onChange={(e) => setReader(e.target.value)}
                placeholder="مثلاً کسانی که به دنبال هدیه تولد هستند"
              />
            </label>
            <label>
              پیوند مرتبط با کالا و مسیر انتشار
              <select value={selected?.id ?? ''} onChange={(e) => setCampaign(e.target.value)}>
                <option value="">ویترین عمومی</option>
                {compatible.map((x) => (
                  <option key={x.id} value={x.id}>
                    {x.title}
                    {x.winner ? ' · عنوان برتر' : ''}
                  </option>
                ))}
              </select>
            </label>
            {reader.trim() && (
              <div className={css.row}>
                {[
                  [
                    'نیاز',
                    'برای ' +
                      reader.trim() +
                      '، موقع انتخاب ' +
                      p.name +
                      ' کدوم مهم‌تره؟ قیمت، کاربرد یا ظاهر؟',
                  ],
                  [
                    'هدیه',
                    'برای ' +
                      reader.trim() +
                      ' دنبال هدیه‌ای؟ از سلیقه‌شون بگو تا ببینیم ' +
                      p.name +
                      ' بهشون میاد یا نه.',
                  ],
                  [
                    'بودجه',
                    'راهنمای خرید ' +
                      p.name +
                      ' برای ' +
                      reader.trim() +
                      ' · حدود بودجه‌ت رو بگو تا گزینه‌ها رو با هم بسنجیم.',
                  ],
                ].map(([label, hook]) => (
                  <button
                    key={label}
                    onClick={() => {
                      if (!text.includes(hook)) write(hook + '\n' + text);
                    }}
                  >
                    شروع با {label}
                  </button>
                ))}
              </div>
            )}
            {selected?.winner && (
              <>
                <p>عنوان موفق در آزمایش صفحه · {selected.winner}</p>
                <button
                  disabled={text.includes(selected.winner)}
                  onClick={() => write(selected.winner + '\n' + text)}
                >
                  ساخت پیش‌نویس با عنوان برتر
                </button>
              </>
            )}
            <Link href="/acquisition/hub#landing">ساخت صفحه و بررسی خریدهای هر عنوان</Link>
            {selected && ['offline', 'organic_search'].includes(selected.channel) && (
              <small>
                پیوند ویژه همان محل است. برای انتشار در رسانه دیگر، پیوند جدا بساز تا منبع خریدار اشتباه نشود.
              </small>
            )}
            {url ? (
              <>
                <small>
                  {medium === 'instagram'
                    ? 'پیوند ویترین را در بخش معرفی صفحه یا برچسب پیوند استوری بگذارید.'
                    : medium === 'telegram'
                      ? 'ورود از این پیوند به نام تلگرام ثبت می‌شود.'
                      : 'ورود از این پیوند در گروه «سایر» ثبت می‌شود.'}
                </small>
                <div className={css.row}>
                  <button onClick={() => copy(url)}>کپی پیوند انتخابی</button>
                  {medium !== 'instagram' && (
                    <button disabled={text.includes(url)} onClick={() => write(text + '\n' + url)}>
                      افزودن پیوند
                    </button>
                  )}
                </div>
              </>
            ) : (
              <Link href="/inquiries#shop-h">فعال کردن ویترین و پیوند جذب مشتری</Link>
            )}
            <details>
              <summary>پاسخ پیشنهادی به مشتری</summary>
              <p>{reply}</p>
              <button onClick={() => copy(reply)}>کپی پاسخ</button>
            </details>
          </section>
          <section className={css.box}>
            <h2>۴ · انتشار</h2>
            {!destination || story ? (
              <p>
                {story
                  ? 'استوری را از بالای صفحه ذخیره و دستی منتشر کنید.'
                  : medium === 'sms' || medium === 'whatsapp'
                    ? 'ارسال در این مسیر دستی است.'
                    : enabled
                      ? 'برای این کانال اتصال تنظیم نشده است. ارسال دستی در دسترس است.'
                      : 'انتشار زمان‌دار غیرفعال است. فعال بودن پیام‌رسانی فروشگاه و تنظیمات سرور را بررسی کنید.'}
              </p>
            ) : (
              <>
                <p>
                  {media[medium]} · <bdi>{destination}</bdi> · دسترسی هنگام ارسال بررسی می‌شود.
                </p>
                <label>
                  زمان تهران · خالی برای اولین نوبت ارسال
                  <input
                    dir="ltr"
                    type="datetime-local"
                    value={due}
                    onChange={(e) => schedule(e.target.value)}
                  />
                </label>
                {!valid ? (
                  <p>موجودی مثبت، طرح کامل و متنی بین ۱ تا ۱۰۰۰ نویسه لازم است.</p>
                ) : (
                  <label className={css.check}>
                    <input
                      type="checkbox"
                      checked={!!nonce}
                      onChange={(e) => confirmPost(e.target.checked ? crypto.randomUUID() : '')}
                    />
                    تصویر، متن، قیمت، مقصد و زمان را بررسی کردم و انتشار را تأیید می‌کنم.
                  </label>
                )}
                <button className={css.main} disabled={!nonce || !valid || busy} onClick={queue}>
                  {busy ? 'در حال ثبت…' : 'ثبت در صف انتشار'}
                </button>
              </>
            )}
            <small>تا پیش از ثبت، تغییرات با خروج از صفحه از دست می‌روند.</small>
          </section>
        </div>
      </div>
      {notice && (
        <div role="status" className={css.notice} onClick={() => say('')}>
          {notice}
        </div>
      )}
      <details className="home-more"><summary>سابقه انتشار</summary><section className={css.box}>
        <h2>سابقه انتشار</h2>
        {!history.length && <p>هنوز پستی در صف ثبت نشده است.</p>}
        {history.map((h) => (
          <article key={h.id}>
            <strong>
              {media[h.channel]} · {states[h.state]}
            </strong>{' '}
            ·{' '}
            {new Date(h.due).toLocaleString('fa-IR', {
              timeZone: 'Asia/Tehran',
              dateStyle: 'medium',
              timeStyle: 'short',
            })}
            <p>{h.caption}</p>
            <small>
              مقصد <bdi>{h.destination}</bdi> {h.receipt && ' · رسید ' + h.receipt}
            </small>
            {h.state === 'queued' && (
              <button
                onClick={async () => {
                  if (window.confirm('انتشار این مورد لغو شود؟'))
                    try {
                      say((await cancel(h.id)) ? 'لغو شد.' : 'وضعیت تغییر کرده است.');
                    } catch {
                      say('وضعیت را دوباره بررسی کنید.');
                    }
                }}
              >
                لغو انتشار
              </button>
            )}
          </article>
        ))}
        <button onClick={() => router.refresh()}>تازه‌سازی سابقه</button>
      </section></details>
    </main>
  );
}
