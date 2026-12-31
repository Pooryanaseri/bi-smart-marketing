import { test } from 'node:test';
import assert from 'node:assert/strict';
import { hiddenTools, ownerMenu, workspaces, account } from '../src/lib/owner-menu.ts';
const profile = { industry_key: 'jewelry', sales_channels: ['in_store'], purchase_cycle: 'yearly' };
test('new shop can reach essentials without analytical or online options in the primary menu', () => {
  const hidden = hiddenTools(null, {}, []);
  const main = ownerMenu
    .flatMap((a) => a.links)
    .filter(([path]) => !hidden.includes(path))
    .map(([path]) => path);
  for (const path of [
    '/accounting',
    '/growth',
    '/growth/diagnosis',
    '/decisions',
    '/goal',
    '/report',
    '/inquiries',
  ])
    assert.ok(main.includes(path));
  for (const path of [
    '/models',
    '/insights',
    '/status',
    '/hours',
    '/preorders',
    '/wholesale',
    '/basket',
    '/tourist',
    '/competitors',
    '/accounting?tab=cheques',
  ])
    assert.ok(!main.includes(path));
  assert.ok(account.some(([url]) => url === '/care'));
});
test('a recorded activity opens a tool even before setup and preserves the purchase cycle', () => {
  const hidden = hiddenTools(
    profile,
    { web: true, orders: true, credit: true, prices: true, hours: true, pairs: true },
    ['/carts', '/replenishment', '/basket'],
  );
  for (const path of ['/carts', '/preorders', '/competitors', '/hours', '/basket', '/accounting?tab=cheques'])
    assert.ok(!hidden.includes(path));
  for (const path of ['/replenishment', '/tourist', '/wholesale']) assert.ok(hidden.includes(path));
  assert.ok(
    !hiddenTools({ ...profile, industry_key: 'handicraft', sales_channels: ['wholesale'] }, {}, []).some(
      (p) => ['/tourist', '/wholesale'].includes(p),
    ),
  );
});
test('combined sections keep access to their original views', () => {
  const paths = workspaces.flat().map(([path]) => path);
  for (const path of [
    '/returns',
    '/sell#missed',
    '/carts',
    '/uplift',
    '/pricing',
    '/content',
    '/gifts',
    '/kpi',
    '/forecast#buy-h',
    '/decisions#evidence-panel',
    '/service-review',
  ])
    assert.ok(paths.includes(path));
});
test('secondary destinations stay in their section without duplicate menu entries', () => {
  const main = ownerMenu.flatMap((group) => group.links.map(([url]) => url));
  for (const [parent, child] of [
    ['/customers', '/customers/groups'],
    ['/products', '/forecast#buy-h'],
  ]) {
    assert.ok(!main.includes(child));
    const tabs = workspaces.find((group) => group.some(([url]) => url === parent));
    assert.ok(tabs?.some(([url]) => url === child));
  }
  assert.ok(!main.includes('/accounting?tab=money'));
});
