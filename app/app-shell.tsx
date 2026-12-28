'use client';
import {returnSupportDeskAction} from './support/actions';
import { permitted } from '@/lib/support-policy';
// The signed-in frame of every page: a side navigation on wide screens, a top bar with a slide-in menu on phones.
// Public pages (an opt-out link /u/..., sign-in) render bare.
import Link from 'next/link';
import { analysisGoalLink } from '@/lib/analysis-goals';
import { usePathname } from 'next/navigation';
import { useEffect, useRef, useState, type ReactNode } from 'react';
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
const TODAY: NavItem = { href: '/', label: 'امروز', icon: 'today' };
const ASK: NavItem = { href: '/assistant', label: BRAND.assistant, icon: 'inquiry' };
const ACCOUNTING: NavItem = { href: '/accounting', label: 'حسابداری', icon: 'book' };
const SELL: NavItem = { href: '/sell', label: 'ثبت فروش', icon: 'cart' };
const CUSTOMERS: NavItem = { href: '/customers', label: 'همه مشتریان', icon: 'users' };
const REPORT: NavItem = { href: '/report', label: 'عملکرد فروشگاه', icon: 'kpi' };
const PRIMARY = [TODAY, SELL, ACCOUNTING];
const GROUPS: { title: string; items: NavItem[] }[] = [
  { title: 'هوش مشتری', items: [
    CUSTOMERS,
    { href:'/follow-ups',label:'صف پیگیری و موعدها',icon:'calendar',ownerOnly:true },
    { href: '/customers/groups', label: 'تنظیم گروه‌های مشتریان', icon: 'users' },
    { href: '/models', label: 'مدل‌های پیش‌بینی رفتار مشتری', icon: 'model' },
  ] },
  { title: 'هوش فروش', items: [
    REPORT,
    { href: '/goal', label: 'هدف درآمد و سود', icon: 'trend' },
    { href: '/growth', label: 'مسیر رشد من', icon: 'trend', ownerOnly: true },
    { href: '/inquiries', label: 'ثبت و بررسی استعلام‌ها', icon: 'inquiry' },
    { href: '/carts', label: 'سبدهای نیمه‌کاره', icon: 'cart' },
    { href: '/preorders', label: 'پیش‌فروش', icon: 'basket' },
    { href: '/forecast', label: 'پیش‌بینی فروش', icon: 'trend' },
    { href: '/hours', label: 'ساعت‌های شلوغ', icon: 'calendar' },
    { href: '/kpi', label: 'عددهای مهم', icon: 'kpi' },
    { href: '/insights', label: 'یافته‌های تحلیلی', icon: 'kpi' },
  ] },
  { title: 'هوش کالا و موجودی', items: [
    { href: '/products', label: 'کالاها', icon: 'tag' },
    { href: '/basket', label: 'فروش مکمل و بسته‌های پیشنهادی', icon: 'basket' },
    { href: '/forecast#buy-h', label: 'برنامه خرید و تأمین کالا', icon: 'repeat' },
    { href: '/returns', label: 'مرجوعی‌ها', icon: 'return' },
  ] },
  { title: 'هوش بازاریابی', items: [
    { href: '/acquisition', label: 'جذب مشتری', icon: 'users' },
    { href: '/report#campaigns-h', label: 'مدیریت کمپین‌ها', icon: 'uplift' },
    { href: '/uplift', label: 'سنجش اثر کمپین‌ها', icon: 'uplift' },
    { href: '/replenishment', label: 'یادآوری خرید دوباره', icon: 'repeat' },
    { href: '/gifts', label: 'هدیه و استوری', icon: 'users' },
    { href: '/content', label: 'محتوا و پیام‌ها', icon: 'calendar' },
    { href: '/calendar', label: 'تقویم مناسبت‌ها', icon: 'calendar' },
  ] },
  { title: 'هوش مالی', items: [
    { href: '/leaks', label: 'نشتی سود و هزینه خرید', icon: 'tag' },
    { href: '/pricing', label: 'قیمت، تخفیف و سود کالا', icon: 'tag' },
    { href: '/wholesale', label: 'قیمت عمده', icon: 'tag' },
  ] },
  { title: 'هوش بازار و رقبا', items: [
    { href: '/competitors', label: 'قیمت رقبا', icon: 'scale' },
    { href: '/tourist', label: 'فصل گردشگری', icon: 'calendar' },
  ] },
  { title: 'مالیات و ورود داده', items: [
    { href: '/tax', label: 'سامانه مودیان', icon: 'book', ownerView: true },
    { href: '/import', label: 'ورود داده', icon: 'upload' },
  ] },
];
const FOOT: NavItem[] = [
  { href:'/care', label:'تماس و شکایت از پشتیبانی', icon:'inquiry', ownerOnly:true },
  { href: '/guide', label: 'راهنما', icon: 'inquiry' },
  { href: '/settings', label: 'تنظیمات', icon: 'settings' },
  { href: '/support', label: 'میز پشتیبان', icon: 'status', supportOnly: true },
  { href: '/status', label: 'وضعیت سامانه', icon: 'status', ownerView: true },
];

const isActive = (path: string, href: string) => (href === '/' ? path === '/' : path === href || path.startsWith(`${href}/`));

function NavLink({ i, path }: { i: NavItem; path: string }) {
  const active = path === i.href;
  const Destination = i.href.includes('#') ? 'a' : Link;
  return (
    <Destination href={i.href} className={`nav-link${active ? ' active' : ''}`} aria-current={active ? 'page' : undefined}>
      <Icon name={i.icon} /><span>{i.label}</span>
    </Destination>
  );
}

function Nav({ tabs = [], monitor, blocked, path, isOwner, seesOwner = isOwner, folded, industry, isOperator = false }: { tabs?: NavItem[]; monitor:boolean; blocked:string[]; path: string; isOwner: boolean; seesOwner?: boolean; folded: string[]; industry: string | null; isOperator?: boolean }) {
  const mine = (items: NavItem[]) => items.filter((i) => permitted(blocked,i.href) && (!i.ownerOnly || isOwner) && (!i.ownerView || seesOwner) && (!i.supportOnly || (seesOwner && !isOwner)));
  const featured = kitOf(industry)?.featured ?? [];
  const vocabulary = vocabOf(industry);
  const [hash, setHash] = useState('');
  useEffect(() => {
    const sync = () => setHash(location.hash);
    sync();
    window.addEventListener('hashchange', sync);
    window.addEventListener('popstate', sync);
    return () => { window.removeEventListener('hashchange', sync); window.removeEventListener('popstate', sync); };
  }, [path]);
  // Keep distinct sections such as /report#campaigns-h when /report is a tab.
  const inMenu = (item: NavItem) => !tabs.some(tab => tab.href === item.href);
  const all = [...PRIMARY, ASK, ...GROUPS.flatMap(g => mine(g.items)), ...mine(FOOT)];
  const current = all.find(i => i.href === path + hash)?.href ??
    all.filter(i => isActive(path, i.href)).sort((a,b) => b.href.length-a.href.length)[0]?.href ?? path;
  return (
    <nav aria-label="منوی اصلی" className="nav">
      {mine(PRIMARY).filter(inMenu).map(i => <NavLink key={i.href} i={i} path={current} />)}
      {GROUPS.map(group => {
        const [first, ...rest] = mine(group.items).filter(inMenu);
        if (!first) return null;
        const links = [first, ...rest.sort((a, b) => Number(featured.includes(b.href)) - Number(featured.includes(a.href)))];
        const secondary = links.filter(i => i !== first && (folded.includes(i.href)||['/kpi','/models','/insights','/hours','/customers/groups','/wholesale','/carts','/preorders','/uplift','/tax','/calendar','/gifts','/replenishment'].includes(i.href)) && !featured.includes(i.href));
        const render = (i: NavItem) => <NavLink key={i.href} path={current} i={i.href === '/products' ? { ...i, label: vocabulary.items } : i} />;
        return (
          <details key={group.title} className="nav-group nav-tools" open={links.some(i => current === i.href) || undefined}>
            <summary className="nav-title">{group.title}</summary>
            {links.filter(i => !secondary.includes(i)).map(render)}
            {secondary.length > 0 && <details className="nav-advanced" open={secondary.some(i => current === i.href) || undefined}>
              <summary>ابزارهای دیگر</summary>{secondary.map(render)}
            </details>}
          </details>
        );
      })}
      {permitted(blocked,ASK.href) && <NavLink i={ASK} path={current} />}
      <div className="nav-group">{mine(FOOT).map((i) => i.href==='/support'?<form key={i.href} action={returnSupportDeskAction}><button className="nav-link"><Icon name="status"/><span>میز پشتیبان</span></button></form>:<NavLink key={i.href} i={i} path={current} />)}</div>
      {monitor && <Link href="/kimia-team" className="nav-link"><Icon name="status"/><span>مدیریت تیم کیمیا</span></Link>}
      {monitor && <Link href="/oversight"  className="nav-link"><Icon name="status"/><span>پایش تیم پشتیبانی</span></Link>}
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
  const pay = isOwner ? <> <Link href="/billing">وضعیت اشتراک و تمدید</Link></> : ' به مالک فروشگاه خبر دهید.';
  if (b.state === 'expired') return <p className="notice danger-notice">اشتراک تمام شده و کارهای خودکار (تحلیل شبانه و فرستادن پیام) متوقف است. داده‌ها سر جایش است.{pay}</p>;
  if (b.state === 'grace') return <p className="notice danger-notice">اشتراک تمام شده است. {faNum(daysTo(b.stopsAt))} روز دیگر کارهای خودکار متوقف می‌شود.{pay}</p>;
  const d = daysTo(b.endsAt);
  if (isOwner && b.state === 'active') return <p className="notice"><Link href="/billing">اشتراک فروشگاه</Link> · {faNum(d)} روز باقی مانده · پایان {new Intl.DateTimeFormat('fa-IR', {dateStyle:'long', timeZone:'Asia/Tehran'}).format(new Date(b.endsAt))}</p>;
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
        <p className="muted" style={{ margin: 0 }}>از همین امروز می‌توانی کار پیشنهادی را امتحان کنی. با ثبت فروش، تحلیل‌های فروشگاه هم به‌تدریج آماده می‌شوند.</p>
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
function matchingElements<T extends HTMLElement>(root: Element, selector: string): T[] {
  return root.matches(selector) ? [root as T, ...root.querySelectorAll<T>(selector)] : [...root.querySelectorAll<T>(selector)];
}

function clampLongText(root: Element) {
  const candidates = matchingElements<HTMLElement>(root, 'main.shell:not(.legal) p:not([data-clamp-seen])');
  const visible = candidates.filter(el => el.offsetParent !== null);
  const measured = visible.filter(el => (el.textContent ?? '').trim().length >= CLAMP_MIN &&
    !el.closest('.notice, [role=alert], [role=status], label, td, .kpi, [data-no-clamp], details:not(.details-block, .settings-group, .msg-kind, .fold-more)') &&
    !el.matches('.story-text, .goal-fit') && !el.querySelector('input, select, textarea, button'));
  for (const el of visible) el.setAttribute('data-clamp-seen', '');
  for (const el of measured) el.setAttribute('data-clamp', 'closed');
  const overflow = measured.map(el => el.scrollHeight > el.clientHeight + 2);
  measured.forEach((el, i) => {
    if (!overflow[i]) { el.removeAttribute('data-clamp'); return; }
    el.tabIndex = 0;
    el.setAttribute('role','button');
    el.setAttribute('aria-expanded','false');
  });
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
function labelStackTables(root: Element) {
  for (const t of matchingElements<HTMLTableElement>(root, 'table.table-stack')) {
    const heads = [...t.querySelectorAll('thead th')].map((th) => th.textContent?.trim() ?? '');
    for (const row of t.querySelectorAll('tbody > tr')) {
      [...row.children].forEach((td, k) => { if (k > 0 && heads[k] && !td.hasAttribute('data-label')) td.setAttribute('data-label', heads[k]); });
    }
  }
}

export function AppShell({ monitor=false, blocked=[], goalSummary, storeName, isOwner, seesOwner = isOwner, folded, industry = null, pinnedAsOf = null, askProfile, billing, setup, isOperator = false, workerStopped = null, supportPicker, notice, children }: {
  monitor?:boolean; blocked?:string[]; goalSummary?: string | null; storeName: string; isOwner: boolean; seesOwner?: boolean; folded: string[]; industry?: string | null; pinnedAsOf?: string | null; askProfile: boolean; billing?: Billing | null; setup?: SetupStep[] | null; isOperator?: boolean; workerStopped?: number | null; notice?: ReactNode; supportPicker?: ReactNode; children: ReactNode;
}) {
  const path = usePathname() ?? '/';
  const tabs:NavItem[]=[TODAY,SELL,{...CUSTOMERS,label:vocabOf(industry).customers},ACCOUNTING];
  if(isOwner)tabs.push({...REPORT,label:'عملکرد'});
  const visibleTabs=tabs.filter(i=>permitted(blocked,i.href));
  const goalLink = seesOwner && analysisGoalLink(path);
  const [open, setOpen] = useState(false);
  const navigating = useNavProgress();
  useEffect(() => { setOpen(false); }, [path]);                 // a link was followed: close the phone menu
  const content = useRef<HTMLDivElement>(null);
  const menu = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const main = content.current;
    if (!main) return;
    if (!location.hash && main.closest('.app-form-view')) main.scrollTop = 0;
    const enhance = (root: Element) => { labelStackTables(root); clampLongText(root); };
    enhance(main);
    let frame = 0;
    const pending = new Set<Element>();
    const observer = new MutationObserver(records => {
      for (const record of records) {
        if (record.type === 'attributes') {
          if (record.target instanceof HTMLDetailsElement && record.target.open) pending.add(record.target);
          continue;
        }
        for (const node of record.addedNodes) {
          const el = node instanceof Element ? node : node.parentElement;
          if (el) pending.add(el.closest('table.table-stack, p') ?? el);
        }
      }
      if (!pending.size || frame) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        for (const root of pending) {
          let parent = root.parentElement;
          while (parent && !pending.has(parent)) parent = parent.parentElement;
          if (!parent && main.contains(root)) enhance(root);
        }
        pending.clear();
      });
    });
    observer.observe(main, {childList:true, subtree:true, attributes:true, attributeFilter:['open']});
    main.addEventListener('click', toggleClamp);
    main.addEventListener('keydown', toggleClamp);
    return () => {
      observer.disconnect();
      cancelAnimationFrame(frame);
      main.removeEventListener('click', toggleClamp);
      main.removeEventListener('keydown', toggleClamp);
    };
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
    const dialog = menu.current;
    if (!dialog) return;
    dialog.showModal();
    const desktop = window.matchMedia('(min-width: 1024px)');
    const onResize = () => { if (desktop.matches) setOpen(false); };
    desktop.addEventListener('change', onResize);
    return () => { desktop.removeEventListener('change', onResize); dialog.close(); };
  }, [open]);
  if (path === '/pos' || path.startsWith('/u/') || path.startsWith('/f/') || path.startsWith('/w/') || path.startsWith('/login')) return <>{notice}{children}</>;

  return (
    <div className={['/sell','/growth','/assistant'].includes(path) ? 'app app-form-view' : 'app'}>
      <a className="skip-content" href="#app-content">رفتن به محتوای صفحه</a>
      <aside className="sidebar">
        <Brand storeName={storeName} />
        <Nav monitor={monitor} blocked={blocked} path={path} isOwner={isOwner} seesOwner={seesOwner} folded={folded} industry={industry} isOperator={isOperator} />
      </aside>
      <header className="appbar">
        <Brand storeName={storeName} />
        <Link href="/sell" className="btn btn-primary appbar-today"><Icon name="cart" size={18} /><span>ثبت فروش</span></Link>
        <Link href={ASK.href} className="appbar-ask" aria-label={ASK.label}><Icon name={ASK.icon} size={18} /><span>بپرس</span></Link>
        <button type="button" className="appbar-menu" aria-expanded={open} aria-controls="drawer" onClick={() => setOpen(true)}>
          <Icon name="menu" /><span className="sr-only">منو</span>
        </button>
      </header>
      <dialog id="drawer" ref={menu} className="drawer" aria-label="منو"
        onCancel={() => setOpen(false)}
        onClick={e => {
          if (e.target instanceof Element && e.target.closest('a[href]')) setOpen(false);
          if (e.target !== e.currentTarget) return;
          const box = e.currentTarget.getBoundingClientRect();
          if (e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom) setOpen(false);
        }}>
        {open && <>
        <div className="drawer-head">
          <Brand storeName={storeName} />
          <button type="button" className="appbar-menu" onClick={() => setOpen(false)}><Icon name="close" /><span className="sr-only">بستن منو</span></button>
        </div>
        <Nav tabs={visibleTabs} monitor={monitor} blocked={blocked} path={path} isOwner={isOwner} seesOwner={seesOwner} folded={folded} industry={industry} isOperator={isOperator} />
        </>}
      </dialog>
      {navigating && <div className="nav-progress" role="progressbar" aria-label="در حال آماده کردن صفحه" />}
      <div ref={content} id="app-content" tabIndex={-1} className="app-main">
        {notice}
        {path!=='/support'&&supportPicker}
        {workerStopped != null && path !== '/status' && (
          <p className="notice danger-notice" role="alert">
            کارهای خودکار {workerStopped >= 120 ? `${faNum(Math.floor(workerStopped / 60))} ساعت` : `${faNum(workerStopped)} دقیقه`} است متوقف‌اند:
            تحلیل شبانه، ارسال پیام‌ها و هشدارها انجام نمی‌شوند. <Link href="/status">وضعیت سامانه و راه حل</Link>
          </p>
        )}
        {(billing || setup || (askProfile && path === '/')) && (
          <div className="shell-top">
            {billing && <BillingBanner b={billing} isOwner={isOwner} />}
            {path === '/' && (setup || askProfile) && (
              <details className="home-more">
                <summary>تنظیمات اولیه فروشگاه (اختیاری)</summary>
                {setup && <SetupCard steps={setup} industry={industry} />}
                {askProfile && <Link className="tap-link" href="/settings#profile-h">تنظیم صنف و متن پیام‌ها</Link>}
              </details>
            )}
          </div>
        )}
        {pinnedAsOf && isOwner && path === '/' && (
          <p className="notice danger-notice">
            تاریخ تحلیل‌ها روی {new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(`${pinnedAsOf}T00:00:00Z`))} ثابت مانده است
            برای بازگشت به تاریخ امروز با پشتیبان تماس بگیرید.
          </p>
        )}
        {goalLink && <aside className="notice" aria-label="هدف فروشگاه">
          {goalSummary && <span>{goalSummary} · </span>}
          <Link className="tap-link" href={goalLink[0]}>{goalLink[1]}</Link>
        </aside>}
        {children}
      </div>
      <nav className="tabbar" style={{gridTemplateColumns:"repeat("+(visibleTabs.length+1)+",minmax(0,1fr))"}} aria-label="کارهای اصلی">
        {visibleTabs.map((i) => {
          const active = isActive(path, i.href);
          return (
            <Link key={i.href} href={i.href} onClick={event => {
              // Re-tapping the current tab returns to the top without clearing a draft.
              if (path !== i.href || location.search || location.hash || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
              event.preventDefault();
              content.current?.scrollTo({ top: 0 });
              window.scrollTo({ top: 0 });
              content.current?.focus({ preventScroll: true });
            }} className={`tab${active ? ' active' : ''}${i.href === '/sell' ? ' tab-sell' : ''}`} aria-current={active ? 'page' : undefined}>
              <span className="tab-icon"><Icon name={i.icon} size={i.href === '/sell' ? 24 : 21} /></span><span className="tab-label">{i.label}</span>
            </Link>
          );
        })}
        <button type="button" className="tab" aria-controls="drawer" aria-expanded={open} onClick={() => setOpen(true)}><span className="tab-icon"><Icon name="menu" /></span><span className="tab-label">بیشتر</span></button>
      </nav>
    </div>
  );
}
