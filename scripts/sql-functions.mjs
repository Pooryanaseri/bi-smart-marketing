#!/usr/bin/env node
// The current definition of every database function, from the migrations (the latest CREATE in an Up section that a
// later DROP has not removed). Large functions (goal_levers and its kind) are redefined by copying their whole body into
// a new migration; this keeps that safe and reviewable:
//
//   npm run fn:show -- public.goal_levers            print the current definition (and where it comes from)
//   npm run fn:redefine -- public.goal_levers add_x  a new migration: Up = the current body to edit, Down = the same body
//                                                    unchanged (a Down that restores exactly what was there)
//   npm run fn:snapshot                              supabase/sql-functions/<schema>.<name>.sql, one file per function: a
//                                                    redefinition shows in review as the lines that changed
//   npm run fn:check                                 the snapshot matches the migrations (tests/function-snapshot.test.mjs)
//
// Pure parsing of the SQL text: function bodies (dollar-quoted) and DO blocks are skipped as a whole, so statements
// written inside them never count.
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
export const MIGRATIONS = path.join(ROOT, 'supabase', 'migrations');
export const SNAPSHOT = path.join(ROOT, 'supabase', 'sql-functions');

const qualify = (name) => (name.includes('.') ? name : `public.${name}`).toLowerCase().replaceAll('"', '');

// argument types as PostgreSQL identifies a function: names, defaults and OUT parameters left out, common aliases joined
const ALIAS = { int: 'integer', int4: 'integer', int8: 'bigint', int2: 'smallint', bool: 'boolean', float8: 'double precision',
  timestamptz: 'timestamp with time zone', timestamp: 'timestamp without time zone', varchar: 'character varying', decimal: 'numeric' };
const TYPE_START = /^(integer|int|int2|int4|int8|bigint|smallint|text|uuid|date|numeric|decimal|boolean|bool|jsonb|json|timestamptz|timestamp|double|float8|real|character|varchar|interval|bytea|inet|time|anyelement|record|regclass|oid|name|void|trigger)\b/;
function splitTop(s) {
  const out = []; let depth = 0, cur = '';
  for (const ch of s) {
    if (ch === '(') depth++;
    if (ch === ')') depth--;
    if (ch === ',' && depth === 0) { out.push(cur); cur = ''; } else cur += ch;
  }
  if (cur.trim()) out.push(cur);
  return out;
}
export function argTypes(params) {
  return splitTop(params).map((p) => p.replace(/\s+(DEFAULT|=)\s[\s\S]*$/i, '').trim().toLowerCase().replace(/\s+/g, ' '))
    .filter((p) => p && !/^(out)\s/.test(p))
    .map((p) => p.replace(/^(in|inout|variadic)\s+/, ''))
    .map((p) => (TYPE_START.test(p) ? p : p.replace(/^[a-z_][a-z0-9_]*\s+/, '')))
    .map((t) => t.replace(/\(\s*\d+(\s*,\s*\d+)?\s*\)/, '').replace(/\s*\[\s*\]/g, '[]').replace(/^public\./, ''))
    .map((t) => t.replace(/^([a-z0-9]+)(\[\])?$/, (_, w, arr) => (ALIAS[w] ?? w) + (arr ?? '')));
}
/** The text inside the parentheses that open at `from` (balanced). */
function parens(sql, from) {
  let depth = 0;
  for (let i = from; i < sql.length; i++) {
    if (sql[i] === '(') depth++;
    else if (sql[i] === ')' && --depth === 0) return { text: sql.slice(from + 1, i), end: i + 1 };
  }
  return null;
}
const key = (name, types) => `${name}(${types.join(',')})`;

/** The Up section of one migration's text. */
export const upOf = (sql) => sql.split('-- +migrate Down')[0];

/**
 * Every CREATE / DROP / RENAME of a function in a piece of SQL, in order. Dollar-quoted bodies and DO blocks are
 * stepped over whole; comment lines never count.
 */
export function statements(sql) {
  const out = [];
  const re = /\bCREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([\w."]+)\s*(?=\()|\bDROP\s+FUNCTION\s+(?:IF\s+EXISTS\s+)?([\w."]+)\s*(\()?|\bALTER\s+FUNCTION\s+([\w."]+)\s*(?=\()|\bDO\s+(\$[A-Za-z_]*\$)|(--[^\n]*)/gi;
  let m;
  while ((m = re.exec(sql))) {
    if (m[6]) continue;
    if (m[5]) {
      const end = sql.indexOf(m[5], m.index + m[0].length);
      re.lastIndex = end < 0 ? sql.length : end + m[5].length;
      continue;
    }
    if (m[2]) {
      const p = m[3] ? parens(sql, m.index + m[0].length - 1) : null;
      out.push({ kind: 'drop', name: qualify(m[2]), types: p ? argTypes(p.text) : null });
      if (p) re.lastIndex = p.end;
      continue;
    }
    if (m[4]) {
      const p = parens(sql, m.index + m[0].length);
      const r = p && /^\s*(RENAME\s+TO|SET\s+SCHEMA)\s+([\w"]+)/i.exec(sql.slice(p.end));
      if (r) {
        const n = qualify(m[4]), [schema, base] = n.split('.'), to = r[2].toLowerCase().replaceAll('"', '');
        out.push({ kind: 'rename', name: n, types: argTypes(p.text), to: /^RENAME/i.test(r[1]) ? `${schema}.${to}` : `${to}.${base}` });
      }
      if (p) re.lastIndex = p.end;
      continue;
    }
    const name = qualify(m[1]);
    const p = parens(sql, m.index + m[0].length);
    const as = /\bAS\s+(\$[A-Za-z_]*\$)/gi;
    as.lastIndex = p.end;
    const a = as.exec(sql);
    if (!a) break;
    const close = sql.indexOf(a[1], a.index + a[0].length);
    const semi = sql.indexOf(';', close + a[1].length);
    if (close < 0 || semi < 0) break;
    out.push({ kind: 'create', name, types: argTypes(p.text), sql: sql.slice(m.index, semi + 1) });
    re.lastIndex = semi + 1;
  }
  return out;
}

/** Map signature -> { name, sql, file } of the functions as the migrations leave them. */
export function currentFunctions(dir = MIGRATIONS) {
  const fns = new Map();
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()) {
    for (const s of statements(upOf(readFileSync(path.join(dir, file), 'utf8')))) {
      if (s.kind === 'drop') {
        for (const k of [...fns.keys()]) if (fns.get(k).name === s.name && (!s.types || k === key(s.name, s.types))) fns.delete(k);
      } else if (s.kind === 'rename') {
        const f = fns.get(key(s.name, s.types));
        if (!f) continue;
        fns.delete(key(s.name, s.types));
        const to = s.to;
        const sql = f.sql.replace(/^(CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+)[\w."]+/i, `$1${to}`);
        fns.set(key(to, s.types), { name: to, sql, file });
      } else {
        fns.set(key(s.name, s.types), { name: s.name, sql: s.sql.replace(/^CREATE\s+FUNCTION/i, 'CREATE OR REPLACE FUNCTION'), file });
      }
    }
  }
  return fns;
}
/** The one current definition of a name (or of a full signature). */
export function findFunction(name, fns = currentFunctions()) {
  const n = qualify(name.replace(/\(.*$/, ''));
  const all = [...fns].filter(([, f]) => f.name === n);
  if (all.length > 1 && name.includes('(')) return fns.get(key(n, argTypes(name.slice(name.indexOf('(') + 1, name.lastIndexOf(')'))))) ?? null;
  if (all.length > 1) throw new Error(`${n} has ${all.length} versions: name the argument types, e.g. ${all[0][0]}`);
  return all[0]?.[1] ?? null;
}

const header = (name, file) => `-- ${name}: generated by \`npm run fn:snapshot\` from supabase/migrations/${file}. Do not edit:\n`
  + '-- change it with a new migration (`npm run fn:redefine`).\n';

/** The snapshot files the migrations call for: file name -> content. */
export function snapshotFiles(fns = currentFunctions()) {
  const files = new Map();
  const count = new Map();
  for (const f of fns.values()) count.set(f.name, (count.get(f.name) ?? 0) + 1);
  for (const [sig, f] of [...fns].sort(([a], [b]) => a.localeCompare(b))) {
    const file = count.get(f.name) > 1 ? `${sig.replace(/[^\w.,]+/g, '_')}.sql` : `${f.name}.sql`;
    files.set(file, `${header(sig, f.file)}\n${f.sql}\n`);
  }
  return files;
}

/** What differs between the snapshot directory and the migrations: [] when in step. */
export function snapshotDiff(dir = SNAPSHOT) {
  const want = snapshotFiles();
  const have = existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith('.sql')) : [];
  const diff = [];
  for (const f of have) if (!want.has(f)) diff.push(`stale: ${f}`);
  for (const [f, content] of want) {
    if (!have.includes(f)) diff.push(`missing: ${f}`);
    else if (readFileSync(path.join(dir, f), 'utf8') !== content) diff.push(`changed: ${f}`);
  }
  return diff;
}

/** A new migration redefining a function: Up = the current body (to edit), Down = the same body (restores it). */
export function redefine(name, slug, dir = MIGRATIONS) {
  const f = findFunction(name, currentFunctions(dir));
  if (!f) throw new Error(`no function ${name} in the migrations`);
  if (!/^[a-z][a-z0-9_]{2,60}$/.test(slug)) throw new Error('the migration name: lowercase letters, digits and _');
  const last = readdirSync(dir).filter((x) => /^\d+_/.test(x)).sort().at(-1);
  const next = String(BigInt(last.split('_')[0]) + 1n);
  const file = path.join(dir, `${next}_${slug}.sql`);
  writeFileSync(file, `-- =============================================================================
-- ${next}_${slug}
-- TODO: what changes in ${f.name} and why (the body below is its current one,
-- from ${f.file}).
-- Down: the body before back.
-- =============================================================================

-- +migrate Up

${f.sql}

-- +migrate Down

${f.sql}
`);
  return file;
}

function main() {
  const [cmd, a, b] = process.argv.slice(2);
  if (cmd === 'show') {
    const f = findFunction(a ?? '');
    if (!f) { console.error(`no function ${a}`); process.exit(1); }
    console.log(`-- from supabase/migrations/${f.file}\n${f.sql}`);
  } else if (cmd === 'redefine') {
    console.log(`written: ${path.relative(ROOT, redefine(a ?? '', b ?? ''))} (edit the Up body; keep the Down as it is)`);
  } else if (cmd === 'snapshot') {
    const files = snapshotFiles();
    if (existsSync(SNAPSHOT)) rmSync(SNAPSHOT, { recursive: true });
    mkdirSync(SNAPSHOT, { recursive: true });
    for (const [f, c] of files) writeFileSync(path.join(SNAPSHOT, f), c);
    console.log(`${files.size} functions in supabase/sql-functions/`);
  } else if (cmd === 'check') {
    const d = snapshotDiff();
    if (d.length) { console.error(`supabase/sql-functions/ is out of step with the migrations (npm run fn:snapshot):\n  ${d.slice(0, 20).join('\n  ')}`); process.exit(1); }
    console.log('supabase/sql-functions/ matches the migrations');
  } else {
    console.error('usage: sql-functions.mjs show <name> | redefine <name> <migration_name> | snapshot | check');
    process.exit(2);
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
