#!/usr/bin/env node
// ============================================================
// audit-rls.mjs — ممیزی فقط‌خواندنیِ Row Level Security و جداسازی مستأجر
// (read-only RLS / tenant-isolation auditor for Supabase/Postgres)
//
// کاربرد / Usage:
//   DATABASE_URL="$YOUR_DATABASE_URL" node scripts/audit-rls.mjs [flags]
//   node scripts/audit-rls.mjs --help
//
// فلگ‌ها / Flags:
//   --json                      خروجی machine-readable (JSON)
//   --tenant-col=NAME           نام ستون مستأجر (پیش‌فرض: seller_id مطابق کیت)
//   --include-schema=SCHEMA     اسکیمای هدف (پیش‌فرض: public، چندتایی با کاما)
//   --fail-on=MODE              no-rls | no-policy | both (پیش‌فرض: both)
//
// متغیرهای محیطی (به ترتیب): DATABASE_URL، SUPABASE_DB_URL، POSTGRES_URL
// کدهای خروج: 0 = PASS، 1 = FAIL (یافته)، 2 = خطای پیکربندی/محیط
// فقط کوئری‌های SELECT صادر می‌شود؛ هیچ DDL/DML اجرا نمی‌شود.
// ============================================================

import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);

const FORBIDDEN = /^\s*(insert|update|delete|drop|alter|truncate|create|grant)\b/i;
const EXIT = { PASS: 0, FAIL: 1, CONFIG: 2 };

function assertReadOnly(sql) {
  const stmts = sql.split(';').map((s) => s.trim()).filter(Boolean);
  for (const s of stmts) {
    if (FORBIDDEN.test(s)) {
      throw new Error(`INTERNAL GUARD: non-read-only statement blocked: ${s.slice(0, 80)}`);
    }
  }
}

function parseArgs(argv) {
  const opts = {
    json: false,
    tenantCol: 'seller_id', // default per kit skill: tenant-isolation uses seller_id
    schemas: ['public'],
    failOn: 'both',
    help: false,
  };
  for (const a of argv) {
    if (a === '--json') opts.json = true;
    else if (a === '--help' || a === '-h') opts.help = true;
    else if (a.startsWith('--tenant-col=')) opts.tenantCol = a.slice('--tenant-col='.length).trim();
    else if (a.startsWith('--include-schema=')) {
      opts.schemas = a.slice('--include-schema='.length).split(',').map((s) => s.trim()).filter(Boolean);
    } else if (a.startsWith('--fail-on=')) {
      const v = a.slice('--fail-on='.length).trim();
      if (!['no-rls', 'no-policy', 'both'].includes(v)) {
        throw new Error(`invalid --fail-on value: ${v} (expected: no-rls | no-policy | both)`);
      }
      opts.failOn = v;
    } else {
      throw new Error(`unknown argument: ${a} (try --help)`);
    }
  }
  if (!/^[a-zA-Z_][a-zA-Z0-9_]*$/.test(opts.tenantCol)) {
    throw new Error(`invalid tenant column name: ${opts.tenantCol}`);
  }
  for (const s of opts.schemas) {
    if (!/^[a-zA-Z_][a-zA-Z0-9_$]*$/.test(s)) {
      throw new Error(`invalid schema name: ${s}`);
    }
  }
  return opts;
}

function pickDbUrl() {
  const vars = ['DATABASE_URL', 'SUPABASE_DB_URL', 'POSTGRES_URL'];
  for (const v of vars) {
    const val = process.env[v];
    if (val && val.trim()) return { url: val.trim(), var: v };
  }
  return null;
}

function loadPg() {
  try {
    return require('pg');
  } catch {
    console.error(
      '❌ وابستگی "pg" یافت نشد / Missing dependency "pg".\n' +
      '   لطفاً ابتدا آن را نصب کنید / Please install it first:\n' +
      '     npm install pg --save-dev\n' +
      '   سپس دوباره اجرا کنید / then re-run: npm run audit:rls'
    );
    process.exit(EXIT.CONFIG);
  }
}

function help() {
  console.log(`audit-rls.mjs — read-only RLS & tenant-isolation auditor

Usage:
  DATABASE_URL="$YOUR_DATABASE_URL" node scripts/audit-rls.mjs [--json] [--tenant-col=NAME]
                              [--include-schema=SCHEMA] [--fail-on=MODE]

Environment (first found wins):
  DATABASE_URL | SUPABASE_DB_URL | POSTGRES_URL

Flags:
  --json                  machine-readable JSON output
  --tenant-col=NAME       tenant column to check policies against (default: seller_id)
  --include-schema=N      target schema(s), comma-separated (default: public)
  --fail-on=MODE          no-rls | no-policy | both (default: both)

Checks:
  Q1  tables with rowsecurity = false            -> "no RLS"
  Q2  tables with RLS enabled but zero policies  -> "RLS on, no policy"
  Q3  tables whose policies never reference the  -> "policy not tenant-scoped"
      tenant column (USING / WITH CHECK)
  Q4  per-table tenant-column presence via
      information_schema (non-tenant tables are
      exempt from Q3)

Exit codes:  0 = PASS   1 = FAIL (findings)   2 = config/env error

Safety: issues only SELECT statements; every statement is asserted
against insert/update/delete/drop/alter/truncate/create/grant.`);
}

function printTable(rows) {
  if (rows.length === 0) return;
  const cols = Object.keys(rows[0]);
  const w = {};
  for (const c of cols) w[c] = Math.max(c.length, ...rows.map((r) => String(r[c] ?? '').length));
  const line = cols.map((c) => '-'.repeat(w[c])).join('-+-');
  console.log(cols.map((c) => c.padEnd(w[c])).join(' | '));
  console.log(line);
  for (const r of rows) console.log(cols.map((c) => String(r[c] ?? '').padEnd(w[c])).join(' | '));
  console.log('');
}

async function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (e) {
    console.error(`❌ خطای آرگومان / argument error: ${e.message}`);
    process.exit(EXIT.CONFIG);
  }
  if (opts.help) {
    help();
    process.exit(EXIT.PASS);
  }

  const picked = pickDbUrl();
  if (!picked) {
    console.error(
      '❌ رشته اتصال پایگاه داده یافت نشد / No database connection string found.\n' +
      '   یکی از این متغیرها را تنظیم کنید / set one of:\n' +
      '     DATABASE_URL | SUPABASE_DB_URL | POSTGRES_URL\n' +
      '   مثال / example:\n' +
      '     DATABASE_URL="$YOUR_DATABASE_URL" node scripts/audit-rls.mjs'
    );
    process.exit(EXIT.CONFIG);
  }

  const { Client } = loadPg();
  const schemaList = opts.schemas;
  const tenantCol = opts.tenantCol;
  const findings = { noRls: [], noPolicy: [], notTenantScoped: [] };

  const connectionString = picked.url;
  const client = new Client({ connectionString, ssl: /supabase\.(co|com)/.test(connectionString) ? { rejectUnauthorized: false } : undefined });
  try {
    await client.connect();

    // Q1 — tables with rowsecurity = false (no RLS)
    const q1 = `
      SELECT n.nspname AS schema, c.relname AS table
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relkind = 'r'
        AND n.nspname = ANY($1::text[])
        AND c.relrowsecurity = false
      ORDER BY 1, 2`;
    assertReadOnly(q1);
    const q1res = await client.query(q1, [schemaList]);

    // Q4 — tenant column presence per table (information_schema)
    const q4 = `
      SELECT table_schema AS schema, table_name AS table,
             COUNT(*) FILTER (WHERE column_name = $2) > 0 AS has_tenant_col
      FROM information_schema.columns
      WHERE table_schema = ANY($1::text[])
      GROUP BY 1, 2`;
    assertReadOnly(q4);
    const q4res = await client.query(q4, [schemaList, tenantCol]);
    const hasTenantCol = new Map(
      q4res.rows.map((r) => [`${r.schema}.${r.table}`, r.has_tenant_col === true])
    );

    // Q2 — RLS enabled but zero policies
    const q2 = `
      SELECT n.nspname AS schema, c.relname AS table
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relkind = 'r'
        AND n.nspname = ANY($1::text[])
        AND c.relrowsecurity = true
        AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_policies p
          WHERE p.schemaname = n.nspname AND p.tablename = c.relname
        )
      ORDER BY 1, 2`;
    assertReadOnly(q2);
    const q2res = await client.query(q2, [schemaList]);

    // Q3 — policies exist but none reference the tenant column
    const q3 = `
      SELECT schemaname AS schema, tablename AS table,
             COUNT(*) AS policies,
             COUNT(*) FILTER (
               WHERE (COALESCE(qual,'') || ' ' || COALESCE(with_check,'')) LIKE '%' || $2 || '%'
             ) AS scoped
      FROM pg_catalog.pg_policies
      WHERE schemaname = ANY($1::text[])
        AND EXISTS (
          SELECT 1 FROM pg_catalog.pg_class c
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = pg_policies.schemaname
            AND c.relname = pg_policies.tablename
            AND c.relkind = 'r' AND c.relrowsecurity = true
        )
      GROUP BY 1, 2
      HAVING COUNT(*) FILTER (
               WHERE (COALESCE(qual,'') || ' ' || COALESCE(with_check,'')) LIKE '%' || $2 || '%'
             ) = 0
      ORDER BY 1, 2`;
    assertReadOnly(q3);
    const q3res = await client.query(q3, [schemaList, tenantCol]);

    for (const r of q1res.rows) findings.noRls.push({ schema: r.schema, table: r.table, kind: 'no-rls', detail: 'rowsecurity = false' });
    for (const r of q2res.rows) findings.noPolicy.push({ schema: r.schema, table: r.table, kind: 'no-policy', detail: 'RLS enabled, 0 policies' });
    for (const r of q3res.rows) {
      // Q4 exemption: tables without the tenant column (e.g. global lookups) are not tenant-scoped tables
      if (!hasTenantCol.get(`${r.schema}.${r.table}`)) continue;
      findings.notTenantScoped.push({ schema: r.schema, table: r.table, kind: 'not-tenant-scoped', detail: `${r.policies} policy(ies), none reference "${tenantCol}"` });
    }

    const total = await (async () => {
      const q = `SELECT COUNT(*)::int AS n
                 FROM pg_catalog.pg_class c
                 JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                 WHERE c.relkind = 'r' AND n.nspname = ANY($1::text[])`;
      assertReadOnly(q);
      const r = await client.query(q, [schemaList]);
      return r.rows[0].n;
    })();
    client.end();

    emit({ opts, picked, findings, total });
  } catch (e) {
    try { await client.end(); } catch {}
    console.error(`❌ خطای اتصال یا اجرا / connection or query error: ${e.message}`);
    process.exit(EXIT.CONFIG);
  }
}

function emit({ opts, picked, findings, total }) {
  const all = [...findings.noRls, ...findings.noPolicy, ...findings.notTenantScoped];
  const counts = {
    noRls: findings.noRls.length,
    noPolicy: findings.noPolicy.length,
    notTenantScoped: findings.notTenantScoped.length,
  };
  const fail =
    (opts.failOn === 'no-rls' && counts.noRls > 0) ||
    (opts.failOn === 'no-policy' && (counts.noPolicy > 0 || counts.notTenantScoped > 0)) ||
    (opts.failOn === 'both' && all.length > 0);

  if (opts.json) {
    console.log(JSON.stringify(
      {
        result: fail ? 'FAIL' : 'PASS',
        exit: fail ? EXIT.FAIL : EXIT.PASS,
        dbVar: picked.var,
        schemas: opts.schemas,
        tenantColumn: opts.tenantCol,
        failOn: opts.failOn,
        totalTables: total,
        counts,
        findings: all,
      },
      null,
      2
    ));
  } else {
    console.log(`RLS Audit  (schemas: ${opts.schemas.join(', ')} | tenant col: ${opts.tenantCol} | env: ${picked.var})`);
    console.log('');
    if (all.length === 0) {
      console.log('✓ No findings. All checked tables pass.');
      console.log('');
    } else {
      printTable(all);
    }
    console.log(`TOTAL tables=${total} | no-RLS=${counts.noRls} | no-policy=${counts.noPolicy} | not-tenant-scoped=${counts.notTenantScoped}`);
    console.log(`RESULT: ${fail ? 'FAIL' : 'PASS'}`);
  }
  process.exit(fail ? EXIT.FAIL : EXIT.PASS);
}

try {
  await main();
} catch (e) {
  console.error(`❌ خطای غیرمنتظره / unexpected error: ${e.message}`);
  process.exit(EXIT.CONFIG);
}
