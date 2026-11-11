import type { AnchorHTMLAttributes } from 'react';

/**
 * A link to the same page with other filters (?days=90, ?segment=VIP, ?tab=…): a plain page load, not a client-side
 * transition. In this app's production build a <Link> that changed only the query of the current page often never
 * finished (the router waited on the new page's data for ever, and every later link waited behind it; 0 of 6 such
 * taps on /kpi worked, while links between pages always did). The cause turned out to be the root app/loading.tsx,
 * removed in 0175 (with it gone a <Link> here arrives too); the plain load stays: it is one less way to get stuck.
 */
export function FilterLink({ href, ...rest }: AnchorHTMLAttributes<HTMLAnchorElement> & { href: string }) {
  return <a href={href} {...rest} />;
}
