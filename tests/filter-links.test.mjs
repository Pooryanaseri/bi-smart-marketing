// A <Link> to the page it sits on with other filters (?days=90, ?segment=…) left the client router waiting for ever in
// the production build (and every later link behind it); such links are <FilterLink> (a plain page load,
// app/filter-link.tsx). This keeps a new one from coming back as <Link>.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, relative, dirname } from 'node:path';

const files = (d) => readdirSync(d).flatMap((n) => { const p = join(d, n); return statSync(p).isDirectory() ? files(p) : p.endsWith('.tsx') ? [p] : []; });

test('no <Link> to its own page with other query parameters', () => {
  const bad = [];
  for (const f of files('app')) {
    const route = `/${relative('app', dirname(f))}`.replace(/\/\([^)]*\)/g, '').replace(/\/$/, '') || '/';
    if (route === '/') continue;                                  // shared components and the home page: hash links only
    const s = readFileSync(f, 'utf8');
    for (const m of s.matchAll(/<Link\b[^>]*?href=\{?[`"']([^`"'\s]*)/g)) {
      if (m[1].split('?')[0].split('#')[0] === route) bad.push(`${f}:${s.slice(0, m.index).split('\n').length} ${m[1]}`);
    }
  }
  assert.deepEqual(bad, [], `use <FilterLink> for these:\n${bad.join('\n')}`);
});

// 0175: the cause — a loading boundary (app/loading.tsx) over pages whose links and forms stay on the same page with
// another query: Next 15 left those taps waiting for ever (a <Link>, and a server action's redirect too: 3 of 3 stuck,
// 0 of 3 without it). The frame shows a progress bar instead (app-shell useNavProgress).
test('no loading.tsx in the app', () => {
  const found = files('app').filter((f) => /(^|\/)loading\.tsx$/.test(f));
  assert.deepEqual(found, [], 'a loading boundary brings back the stuck same-page taps; use the progress bar');
});
