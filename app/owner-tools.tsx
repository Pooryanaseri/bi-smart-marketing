'use client';
import { account, ownerMenu, workspaces, type Destination } from '@/lib/owner-menu';
import { FilterLink } from './filter-link';

export function OwnerMenu({ path, folded, operator }: { path: string; folded: string[]; operator: boolean }) {
  const links = (items: Destination[]) =>
    items.map(([href, label]) => (
      <FilterLink
        key={href}
        href={href}
        className={'nav-link' + (href === path ? ' active' : '')}
        aria-current={href === path ? 'page' : undefined}
      >
        {label}
      </FilterLink>
    ));
  const group = workspaces.find((items) => items.some(([url]) => url === path));
  const current = group?.find(([url]) => url === path);
  const areas = ownerMenu.map((area) => {
    const items = area.links.filter(([href]) => href === path || !folded.includes(href));
    if (
      current &&
      group &&
      area.links.some(([url]) => url === group[0][0]) &&
      !ownerMenu.some((section) => section.links.some(([url]) => url === path))
    )
      items.push(current);
    return { ...area, links: items };
  });
  return (
    <>
      {areas.map(
        ({ title, links: items }) =>
          items.length > 0 && (
            <details
              key={title}
              className="nav-group nav-tools"
              open={items.some(([url]) => url === path) || undefined}
            >
              <summary className="nav-title">{title}</summary>
              {links(items)}
            </details>
          ),
      )}
      {links([['/assistant', 'کیمیاگر']])}
      <details className="nav-group nav-tools" open={account.some(([url]) => url === path) || undefined}>
        <summary className="nav-title">حساب کاربری</summary>
        {links(account)}
        {operator && links([['/models', 'ارزیابی فنی مدل‌ها']])}
      </details>
    </>
  );
}
export function OwnerTools({ path, folded }: { path: string; folded: string[] }) {
  const active = path === '/insights' ? '/decisions' : path;
  const tabs = workspaces.find((items) => items.some(([url]) => url === active));
  const hidden = new Map(
    [...ownerMenu.flatMap((a) => a.links), ...workspaces.flat()].filter(
      ([url]) => folded.includes(url) && url !== '/models',
    ),
  );
  if (path === '/settings')
    return (
      <details className="shell-top home-more">
        <summary>ابزارهای اختیاری و وضعیت سامانه</summary>
        <p>
          این ابزارها بر اساس نوع فعالیت و اطلاعات ثبت‌شده در منو ظاهر می‌شوند. برای شروع هم می‌توانید از
          اینجا وارد شوید.
        </p>
        <div className="owner-tools">
          {[...hidden.entries(), ['/status', 'وضعیت سامانه']].map(([url, name]) => (
            <FilterLink key={url} href={url}>
              {name}
            </FilterLink>
          ))}
        </div>
      </details>
    );
  if (!tabs) return null;
  return (
    <nav className="owner-tools shell-top" aria-label="بخش‌های مرتبط">
      {tabs
        .filter(([url]) => url === active || !folded.includes(url))
        .map(([url, label]) => (
          <FilterLink key={url} href={url} aria-current={url === active ? 'page' : undefined}>
            {label}
          </FilterLink>
        ))}
    </nav>
  );
}
