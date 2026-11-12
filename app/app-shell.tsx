'use client';
// The signed-in frame of every page: a side navigation on wide screens, a top bar with a slide-in menu on phones.
// Public pages (an opt-out link /u/..., sign-in) render bare.
import Link from 'next/link';
import { usePathname } from 'next/navigation';
import { useEffect, useState, type ReactNode } from 'react';
import { kitOf, vocabOf } from '@/lib/industry-kits.mjs';
import { BRAND } from '@/lib/brand.mjs';

type IconName = 'home' | 'today' | 'kpi' | 'inquiry' | 'cart' | 'return' | 'users' | 'trend' | 'uplift' | 'basket' | 'repeat'
  | 'calendar' | 'tag' | 'scale' | 'model' | 'book' | 'upload' | 'settings' | 'status' | 'logout' | 'menu' | 'close';

// 24x24 stroke icons (decorative: every link also carries its text)
const PATHS: Record<IconName, string> = {
  home: 'M3 10.5 12 3l9 7.5V20a1 1 0 0 1-1 1h-5v-6H9v6H4a1 1 0 0 1-1-1z',
  today: 'M12 3v2M12 19v2M4.2 4.2l1.4 1.4M18.4 18.4l1.4 1.4M3 12h2M19 12h2M4.2 19.8l1.4-1.4M18.4 5.6l1.4-1.4M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8z',
  kpi: 'M4 20V10M10 20V4M16 20v-7M22 20H2',
  inquiry: 'M21 12a8 8 0 0 1-11.6 7.1L4 20l1-4.6A8 8 0 1 1 21 12zM9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.6.3-1 .8-1 1.5V14M12 17h.01',
  cart: 'M3 4h2l2.4 11.2a1 1 0 0 0 1 .8h9.2a1 1 0 0 0 1-.8L21 8H6.2M9 20a1 1 0 1 0 0-2 1 1 0 0 0 0 2zM18 20a1 1 0 1 0 0-2 1 1 0 0 0 0 2z',
  return: 'M9 14 4 9l5-5M4 9h11a5 5 0 0 1 0 10h-3',
  users: 'M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2M9 11a4 4 0 1 0 0-8 4 4 0 0 0 0 8zM22 21v-2a4 4 0 0 0-3-3.9M16 3.1a4 4 0 0 1 0 7.8',
  trend: 'M3 17l6-6 4 4 8-8M15 7h6v6',
  uplift: 'M3 11v2a1 1 0 0 0 1 1h2l5 4V6L6 10H4a1 1 0 0 0-1 1zM15.5 8.5a5 5 0 0 1 0 7M18.5 5.5a9 9 0 0 1 0 13',
  basket: 'M21 8 12 3 3 8v8l9 5 9-5zM3 8l9 5 9-5M12 13v8',
  repeat: 'M17 2l4 4-4 4M3 11V9a3 3 0 0 1 3-3h15M7 22l-4-4 4-4M21 13v2a3 3 0 0 1-3 3H3',
  calendar: 'M4 5h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1zM16 3v4M8 3v4M3 10h18',
  tag: 'M20.6 13.4 13.4 20.6a2 2 0 0 1-2.8 0L3 13V3h10l7.6 7.6a2 2 0 0 1 0 2.8zM7.5 7.5h.01',
  scale: 'M12 3v18M5 7h14M5 7l-3 7a4 4 0 0 0 6 0zM19 7l-3 7a4 4 0 0 0 6 0zM8 21h8',
  model: 'M9 3h6M12 3v4M5 9h14a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2zM9 14h.01M15 14h.01',
  book: 'M4 19.5A2.5 2.5 0 0 1 6.5 17H20V3H6.5A2.5 2.5 0 0 0 4 5.5zM4 19.5A2.5 2.5 0 0 0 6.5 22H20v-5',
  upload: 'M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4M17 8l-5-5-5 5M12 3v12',
  settings: 'M12 15a3 3 0 1 0 0-6 3 3 0 0 0 0 6zM19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-2.8 1.2V21a2 2 0 1 1-4 0v-.1A1.7 1.7 0 0 0 7.3 19.6l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1A1.7 1.7 0 0 0 3.3 14H3a2 2 0 1 1 0-4h.1A1.7 1.7 0 0 0 4.6 7.3l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1A1.7 1.7 0 0 0 10 3.3V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 2.8 1.2l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1A1.7 1.7 0 0 0 20.7 10H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z',
  status: 'M22 12h-4l-3 9L9 3l-3 9H2',
  logout: 'M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4M16 17l5-5-5-5M21 12H9',
  menu: 'M3 6h18M3 12h18M3 18h18',
  close: 'M18 6 6 18M6 6l12 12',
};

export function Icon({ name, size = 20 }: { name: IconName; size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.8}
      strokeLinecap="round" strokeLinejoin="round" aria-hidden focusable="false" className={`icon icon-${name}`}>
      <path d={PATHS[name]} />
    </svg>
  );
}

interface NavItem { href: string; label: string; icon: IconName; ownerOnly?: boolean; ownerView?: boolean; supportOnly?: boolean }
// The five things a store does every day, always in view.
const MAIN: NavItem[] = [
  { href: '/', label: 'امروز', icon: 'today' },
  { href: '/sell', label: 'ثبت فروش', icon: 'cart' },
  { href: '/products', label: 'کالاها', icon: 'tag' },
  { href: '/customers', label: 'مشتریان', icon: 'users' },
  { href: '/accounting', label: 'حسابداری', icon: 'book' },
];
// «کیمیاگر» (BRAND.assistant: the store's own data in plain answers): always in view, under the main items and in the phone's top bar
const ASK: NavItem = { href: '/assistant', label: BRAND.assistant, icon: 'inquiry' };
// Everything else, under «گزارش‌ها و ابزارها» (closed until opened, or while one of its pages is open).
// `advanced`: pages this kind of store rarely needs (the layout's `folded`, from the business profile, 0093);
// folded away, still one click off
const TOOLS: { title: string; advanced?: boolean; items: NavItem[] }[] = [
  { title: 'گزارش‌ها', items: [
    { href: '/report', label: 'گزارش فروشگاه', icon: 'kpi' },
    { href: '/goal', label: 'هدف سود', icon: 'trend' },
    { href: '/leaks', label: 'نشتی سود', icon: 'tag' },
    { href: '/hours', label: 'ساعت‌های شلوغ', icon: 'calendar' },
    { href: '/insights', label: 'از داده تا ارزش', icon: 'kpi' },
    { href: '/kpi', label: 'عددهای مهم', icon: 'kpi' },
    { href: '/forecast', label: 'پیش‌بینی فروش', icon: 'trend' },
    { href: '/uplift', label: 'اثر کمپین‌ها', icon: 'uplift' },
  ] },
  { title: 'فروش و مشتری', items: [
    { href: '/inquiries', label: 'استعلام‌ها', icon: 'inquiry' },
    { href: '/returns', label: 'مرجوعی‌ها', icon: 'return' },
    { href: '/gifts', label: 'هدیه و استوری', icon: 'users' },
    { href: '/acquisition', label: 'جذب مشتری', icon: 'users' },
    { href: '/carts', label: 'سبد نیمه‌کاره سایت', icon: 'cart' },
  ] },
  { title: 'بازاریابی', items: [
    { href: '/content', label: 'پیشنهاد و محتوای هفته', icon: 'calendar' },
    { href: '/preorders', label: 'پیش‌فروش', icon: 'basket' },
    { href: '/tourist', label: 'فصل گردشگری', icon: 'calendar' },
    { href: '/basket', label: 'سبد و بسته', icon: 'basket' },
    { href: '/replenishment', label: 'خرید دوباره', icon: 'repeat' },
    { href: '/calendar', label: 'تقویم مناسبت‌ها', icon: 'calendar' },
  ] },
  { title: 'قیمت', items: [
    { href: '/pricing', label: 'قیمت و تخفیف', icon: 'tag' },
    { href: '/competitors', label: 'قیمت رقبا', icon: 'scale' },
    { href: '/wholesale', label: 'قیمت عمده', icon: 'tag' },
  ] },
  { title: 'داده و مالیات', items: [
    { href: '/import', label: 'ورود داده', icon: 'upload' },
    { href: '/tax', label: 'سامانه مودیان', icon: 'book', ownerView: true },
  ] },
  { title: 'پیشرفته', advanced: true, items: [
    { href: '/models', label: 'مدل‌های پیش‌بینی', icon: 'model' },
  ] },
];
const FOOT: NavItem[] = [
  { href: '/guide', label: 'راهنما', icon: 'inquiry' },
  { href: '/settings', label: 'تنظیمات', icon: 'settings' },
  { href: '/support', label: 'میز پشتیبان', icon: 'status', supportOnly: true },
  { href: '/status', label: 'وضعیت سامانه', icon: 'status', ownerView: true },
];

/** The tools this kind of store uses most (industry-kits.mjs), in its order: shown on their own, above the rest. */
function featuredFor(featured: string[]) {
  const all = TOOLS.flatMap((g) => g.items);
  return featured.map((h) => all.find((i) => i.href === h)).filter((i): i is NavItem => i != null);
}

/** The tools for this store: featured pages leave their group (they are shown above), folded pages move into
 *  «پیشرفته»; a group left empty is not shown. */
function toolsFor(folded: string[], featured: string[]) {
  const fold = new Set(folded), top = new Set(featured);
  const moved = TOOLS.flatMap((g) => (g.advanced ? [] : g.items.filter((i) => fold.has(i.href) && !top.has(i.href))));
  return TOOLS.map((g) => (g.advanced
    ? { ...g, items: [...moved, ...g.items.filter((i) => !moved.includes(i) && !top.has(i.href))] }
    : { ...g, items: g.items.filter((i) => !fold.has(i.href) && !top.has(i.href)) }))
    .filter((g) => g.items.length > 0);
}

/** The five main items in this kind of store's words («منو» for a cafe, «خدمات» for a salon). */
function mainFor(industry: string | null) {
  const v = vocabOf(industry);
  return MAIN.map((i) => (i.href === '/products' ? { ...i, label: v.items } : i.href === '/customers' ? { ...i, label: v.customers } : i));
}

const isActive = (path: string, href: string) => (href === '/' ? path === '/' : path === href || path.startsWith(`${href}/`));

function NavLink({ i, path }: { i: NavItem; path: string }) {
  const active = isActive(path, i.href);
  return (
    <Link href={i.href} className={`nav-link${active ? ' active' : ''}`} aria-current={active ? 'page' : undefined}>
      <Icon name={i.icon} /><span>{i.label}</span>
    </Link>
  );
}

function Nav({ path, isOwner, seesOwner = isOwner, folded, industry, isOperator = false }: { path: string; isOwner: boolean; seesOwner?: boolean; folded: string[]; industry: string | null; isOperator?: boolean }) {
  const mine = (items: NavItem[]) => items.filter((i) => (!i.ownerOnly || isOwner) && (!i.ownerView || seesOwner) && (!i.supportOnly || (seesOwner && !isOwner)));
  const kit = kitOf(industry);
  const featured = mine(featuredFor(kit?.featured ?? []));
  const tools = toolsFor(folded, featured.map((i) => i.href)).map((g) => ({ ...g, items: mine(g.items) })).filter((g) => g.items.length > 0);
  const inTools = tools.some((g) => g.items.some((i) => isActive(path, i.href)));
  return (
    <nav aria-label="منوی اصلی" className="nav">
      <div className="nav-group">{mine(mainFor(industry)).map((i) => <NavLink key={i.href} i={i} path={path} />)}</div>
      <Link href={ASK.href} className={`nav-ask${isActive(path, ASK.href) ? ' active' : ''}`} aria-current={isActive(path, ASK.href) ? 'page' : undefined}>
        <Icon name={ASK.icon} /><span><strong>{ASK.label}</strong><small>بپرس: چی بفروشم؟ به کی زنگ بزنم؟</small></span>
      </Link>
      {kit && featured.length > 0 && (
        <div className="nav-group nav-featured">
          <div className="nav-title"><span aria-hidden>{kit.icon}</span> ویژه {kit.label}</div>
          {featured.map((i) => <NavLink key={i.href} i={i} path={path} />)}
        </div>
      )}
      <details className="nav-group nav-tools" open={inTools || undefined}>
        <summary className="nav-title">گزارش‌ها و ابزارها</summary>
        {tools.map((g) => (
          <div key={g.title} className="nav-subgroup">
            <div className="nav-subtitle">{g.title}</div>
            {g.items.map((i) => <NavLink key={i.href} i={i} path={path} />)}
          </div>
        ))}
      </details>
      <div className="nav-group">{mine(FOOT).map((i) => <NavLink key={i.href} i={i} path={path} />)}</div>
      {isOperator && (
        <div className="nav-group"><div className="nav-title">سرویس</div>
          <Link href="/admin" className={`nav-link${isActive(path, '/admin') ? ' active' : ''}`}><Icon name="settings" /><span>مدیریت سرویس</span></Link>
        </div>
      )}
      <form action="/api/logout" method="post" className="nav-logout">
        <button type="submit" className="nav-link"><Icon name="logout" /><span>خروج</span></button>
      </form>
    </nav>
  );
}

function Brand({ storeName }: { storeName: string }) {
  return (
    <Link href="/" className="app-brand">
      <span className="brand-mark" aria-hidden>{BRAND.mark}</span>
      <span className="app-brand-text"><strong>{storeName}</strong><small>{BRAND.name} · هوش مصنوعی فروشگاه</small></span>
    </Link>
  );
}

export interface Billing { state: 'trial' | 'active' | 'grace' | 'expired'; endsAt: string; stopsAt: string }
export interface SetupStep { key: string; done: boolean; text: string; href: string }

const daysTo = (iso: string) => Math.max(0, Math.ceil((new Date(iso).getTime() - Date.now()) / 86_400_000));
const faNum = (n: number) => n.toLocaleString('fa-IR');

/** Only when something must be done: the last 3 days of the trial or the subscription, the grace days, a stop. */
function BillingBanner({ b, isOwner }: { b: Billing; isOwner: boolean }) {
  const pay = isOwner ? <> <Link href="/billing">پرداخت اشتراک</Link></> : ' به مالک فروشگاه خبر دهید.';
  if (b.state === 'expired') return <p className="notice danger-notice">اشتراک تمام شده و کارهای خودکار (تحلیل شبانه و فرستادن پیام) متوقف است. داده‌ها سر جایش است.{pay}</p>;
  if (b.state === 'grace') return <p className="notice danger-notice">اشتراک تمام شده است. {faNum(daysTo(b.stopsAt))} روز دیگر کارهای خودکار متوقف می‌شود.{pay}</p>;
  const d = daysTo(b.endsAt);
  if (d > 3) return null;
  return <p className="notice">{b.state === 'trial' ? 'دوره رایگان' : 'اشتراک'} {d === 0 ? 'امروز' : `${faNum(d)} روز دیگر`} تمام می‌شود.{pay}</p>;
}

/** A store that just signed up: the steps that make the analyses possible, until each is done; then the first
 *  things its kind of store gets the most from (industry-kits.mjs). */
function SetupCard({ steps, industry }: { steps: SetupStep[]; industry: string | null }) {
  const kit = kitOf(industry);
  return (
    <section className="card setup-card" aria-labelledby="setup-h">
      <div className="card-body">
        <h2 id="setup-h" style={{ marginBlock: 0, fontSize: 17 }}>شروع کار: {faNum(steps.filter((s) => s.done).length)} از {faNum(steps.length)}</h2>
        <ol className="setup-steps">
          {steps.map((s) => (
            <li key={s.key} className={s.done ? 'done' : undefined}>
              {s.done ? <span>✓ {s.text}</span> : <Link href={s.href}>{s.text}</Link>}
            </li>
          ))}
        </ol>
        {kit && (
          <>
            <h3 style={{ marginBlock: 0, fontSize: 15 }}><span aria-hidden>{kit.icon}</span> برای {kit.label}، بعد از این‌ها:</h3>
            <ul className="setup-steps setup-tips">
              {kit.tips.map((t) => <li key={t.text}><Link href={t.href}>{t.text}</Link></li>)}
            </ul>
            {kit.note && <p className="notice" style={{ margin: 0 }}>{kit.note}</p>}
          </>
        )}
        <p className="muted" style={{ margin: 0 }}>تحلیل‌ها از شب بعد از ورود فروش‌ها ساخته می‌شوند؛ هر پیشنهاد فقط وقتی نشان داده می‌شود که داده کافی پشتش باشد.</p>
      </div>
    </section>
  );
}

/**
 * A long paragraph (an explanation, a method note) shows its first two lines and «ادامه ▾»; a tap shows all of it and
 * another folds it back. Nothing is removed: the whole text stays in the page (screen readers and search read it all).
 * Left as they are: notices and alerts, anything inside a form's labels, table cells, the legal pages, short text, what
 * sits in a small fold the person opened (a «why» or the evidence: they asked for it; a page's folded groups still fold), a goal's verdict (.goal-fit), and the texts a seller sends or copies (.story-text; [data-no-clamp] on anything else that must stay whole).
 */
const CLAMP_MIN = 160;
function clampLongText() {
  for (const el of document.querySelectorAll<HTMLElement>('main.shell:not(.legal) p:not([data-clamp-seen])')) {
    if (el.offsetParent === null) continue;                     // inside a closed section: checked when it opens
    el.setAttribute('data-clamp-seen', '');
    if ((el.textContent ?? '').trim().length < CLAMP_MIN || el.closest('.notice, [role=alert], [role=status], label, td, .kpi, [data-no-clamp], details:not(.details-block, .settings-group, .msg-kind, .fold-more)') || el.matches('.story-text, .goal-fit')
      || el.querySelector('input, select, textarea, button')) continue;
    el.setAttribute('data-clamp', 'closed');
    if (el.scrollHeight <= el.clientHeight + 2) { el.removeAttribute('data-clamp'); continue; }   // two lines already hold it
    el.setAttribute('tabindex', '0'); el.setAttribute('role', 'button'); el.setAttribute('aria-expanded', 'false');
  }
}
function toggleClamp(e: Event) {
  const el = (e.target as HTMLElement | null)?.closest<HTMLElement>('[data-clamp]');
  if (!el || (e.target as HTMLElement).closest('a')) return;    // a link inside still works as a link
  if (e instanceof KeyboardEvent && e.key !== 'Enter' && e.key !== ' ') return;
  e.preventDefault();
  const open = el.getAttribute('data-clamp') !== 'open';
  el.setAttribute('data-clamp', open ? 'open' : 'closed'); el.setAttribute('aria-expanded', String(open));
}

/**
 * A thin bar at the top from a tap on a link of the app until the new address is there, so a page that takes a moment
 * on the server never looks like a frozen app. (It replaces app/loading.tsx: under that root loading boundary Next 15
 * left a link or a form that stays on the same page with another query — /kpi?days=90, a goal tab, a saved setting —
 * waiting for ever; without it every such tap arrived. 0175.) Gone after 20 s at the latest.
 */
function useNavProgress() {
  const [target, setTarget] = useState<string | null>(null);
  useEffect(() => {
    const onClick = (e: MouseEvent) => {
      if (e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const a = (e.target as HTMLElement | null)?.closest?.('a[href]') as HTMLAnchorElement | null;
      if (!a || (a.target && a.target !== '_self') || a.hasAttribute('download')) return;
      const u = new URL(a.href, location.href);
      if (u.origin !== location.origin || !/^https?:$/.test(u.protocol)) return;
      const to = u.pathname + u.search, now = location.pathname + location.search;
      if (to === now) return;                                     // a hash on this page: nothing loads
      setTarget(to);
    };
    document.addEventListener('click', onClick, true);
    return () => document.removeEventListener('click', onClick, true);
  }, []);
  useEffect(() => {
    if (!target) return;
    const started = Date.now();
    const t = setInterval(() => {
      if (location.pathname + location.search === target || Date.now() - started > 20_000) setTarget(null);
    }, 100);
    return () => clearInterval(t);
  }, [target]);
  return target != null;
}

/** Each cell of a `.table-stack` table gets its column's name (data-label), shown before it when the row becomes a card. */
function labelStackTables() {
  for (const t of document.querySelectorAll<HTMLTableElement>('table.table-stack')) {
    const heads = [...t.querySelectorAll('thead th')].map((th) => th.textContent?.trim() ?? '');
    for (const row of t.querySelectorAll('tbody > tr')) {
      [...row.children].forEach((td, k) => { if (k > 0 && heads[k] && !td.hasAttribute('data-label')) td.setAttribute('data-label', heads[k]); });
    }
  }
}

export function AppShell({ storeName, isOwner, seesOwner = isOwner, folded, industry = null, pinnedAsOf = null, askProfile, billing, setup, isOperator = false, workerStopped = null, notice, children }: {
  storeName: string; isOwner: boolean; seesOwner?: boolean; folded: string[]; industry?: string | null; pinnedAsOf?: string | null; askProfile: boolean; billing?: Billing | null; setup?: SetupStep[] | null; isOperator?: boolean; workerStopped?: number | null; notice?: ReactNode; children: ReactNode;
}) {
  const path = usePathname() ?? '/';
  const [open, setOpen] = useState(false);
  const navigating = useNavProgress();
  useEffect(() => { setOpen(false); }, [path]);                 // a link was followed: close the phone menu
  useEffect(() => {                                             // phone: wide tables read as cards (globals.css .table-stack)
    labelStackTables(); clampLongText();
    // a table or a paragraph that arrives later (a streamed section, a page after its loading screen, a section opened)
    // is handled when it lands
    let queued = false;
    const obs = new MutationObserver(() => { if (!queued) { queued = true; requestAnimationFrame(() => { queued = false; labelStackTables(); clampLongText(); }); } });
    obs.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['open'] });
    document.addEventListener('click', toggleClamp); document.addEventListener('keydown', toggleClamp);
    return () => { obs.disconnect(); document.removeEventListener('click', toggleClamp); document.removeEventListener('keydown', toggleClamp); };
  }, [path]);
  useEffect(() => {                                             // a link to #section opens the folded group around it
    const reveal = () => {
      const el = location.hash ? document.getElementById(decodeURIComponent(location.hash.slice(1))) : null;
      if (!el) return;
      for (let d = el.closest('details'); d; d = d.parentElement?.closest('details') ?? null) d.open = true;
      el.scrollIntoView({ block: 'start' });
    };
    reveal();
    window.addEventListener('hashchange', reveal);
    return () => window.removeEventListener('hashchange', reveal);
  }, [path]);
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') setOpen(false); };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open]);
  if (path.startsWith('/u/') || path.startsWith('/f/') || path.startsWith('/w/') || path.startsWith('/login')) return <>{notice}{children}</>;

  return (
    <div className="app">
      <aside className="sidebar">
        <Brand storeName={storeName} />
        <Nav path={path} isOwner={isOwner} seesOwner={seesOwner} folded={folded} industry={industry} isOperator={isOperator} />
      </aside>
      <header className="appbar">
        <Brand storeName={storeName} />
        <Link href="/sell" className="btn btn-primary appbar-today"><Icon name="cart" size={18} /><span>ثبت فروش</span></Link>
        <Link href={ASK.href} className="appbar-ask" aria-label={ASK.label}><Icon name={ASK.icon} size={18} /><span>بپرس</span></Link>
        <button type="button" className="appbar-menu" aria-expanded={open} aria-controls="drawer" onClick={() => setOpen(true)}>
          <Icon name="menu" /><span className="sr-only">منو</span>
        </button>
      </header>
      {open && <div className="drawer-backdrop" onClick={() => setOpen(false)} aria-hidden />}
      <div id="drawer" className={`drawer${open ? ' open' : ''}`} role="dialog" aria-modal="true" aria-label="منو" hidden={!open}>
        <div className="drawer-head">
          <Brand storeName={storeName} />
          <button type="button" className="appbar-menu" onClick={() => setOpen(false)}><Icon name="close" /><span className="sr-only">بستن منو</span></button>
        </div>
        <Nav path={path} isOwner={isOwner} seesOwner={seesOwner} folded={folded} industry={industry} isOperator={isOperator} />
      </div>
      {navigating && <div className="nav-progress" role="progressbar" aria-label="در حال آماده کردن صفحه" />}
      <div className="app-main">
        {notice}
        {workerStopped != null && path !== '/status' && (
          <p className="notice danger-notice" role="alert">
            کارهای خودکار {workerStopped >= 120 ? `${faNum(Math.floor(workerStopped / 60))} ساعت` : `${faNum(workerStopped)} دقیقه`} است متوقف‌اند:
            تحلیل شبانه، ارسال پیام‌ها و هشدارها انجام نمی‌شوند. <Link href="/status">وضعیت سامانه و راه حل</Link>
          </p>
        )}
        {(billing || setup) && (
          <div className="shell-top">
            {billing && <BillingBanner b={billing} isOwner={isOwner} />}
            {setup && path === '/' && <SetupCard steps={setup} industry={industry} />}
          </div>
        )}
        {pinnedAsOf && isOwner && path === '/' && (
          <p className="notice danger-notice">
            تاریخ تحلیل‌ها روی {new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(`${pinnedAsOf}T00:00:00Z`))} ثابت مانده است
            (تنظیم ANALYTICS_AS_OF). برای اینکه اپ تاریخ امروز را نشان دهد، آن را در Vercel → Settings → Environment Variables پاک کنید و Redeploy بزنید.
          </p>
        )}
        {askProfile && path === '/' && (
          <p className="notice profile-ask">
            نوع کسب‌وکارتان را مشخص کنید تا مرزها، منو و لحن پیام‌ها متناسب با فروشگاه شما شود (دو دقیقه).{' '}
            <Link href="/settings#profile-h">مشخص کردن نوع کسب‌وکار</Link>
          </p>
        )}
        {children}
      </div>
      <nav className="tabbar" aria-label="کارهای اصلی">
        {mainFor(industry).map((i) => {
          const active = isActive(path, i.href);
          return (
            <Link key={i.href} href={i.href} className={`tab${active ? ' active' : ''}${i.href === '/sell' ? ' tab-sell' : ''}`} aria-current={active ? 'page' : undefined}>
              <span className="tab-icon"><Icon name={i.icon} size={i.href === '/sell' ? 24 : 21} /></span><span className="tab-label">{i.label}</span>
            </Link>
          );
        })}
      </nav>
    </div>
  );
}
