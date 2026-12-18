// Bare PostgreSQL only. No Supabase credentials, Auth API, test fixtures or service_role.
import pg from 'pg';
import { readFile } from 'node:fs/promises';
import { databaseUrl } from './lib/db-guard.mjs';
import { loadMigrations, ensureLedger, applied, inTx } from './migrate.mjs';

const marker = 'app_meta.kimia_postgres_install';
const reserved = [
  'anon',
  'authenticated',
  'app_runtime',
  'app_jobs',
  'app_worker',
  'app_public_actions',
  'app_definer',
  'service_role',
  'supabase_auth_admin',
];

async function prepare(db) {
  const {
    rows: [r],
  } = await db.query(`
    SELECT current_setting('server_version_num')::int AS version, current_user AS installer,
           rolcreaterole, rolinherit, rolsuper,
           current_database() AS name, datdba=pg_roles.oid AS owns,
           to_regclass('${marker}') IS NOT NULL AS installed
    FROM pg_roles JOIN pg_database ON datname=current_database() WHERE rolname=current_user`);
  if (r.version < 150000 || r.name === 'postgres' || r.name.startsWith('template'))
    throw new Error('Use a dedicated PostgreSQL 15+ database, not a maintenance database.');
  if (!r.owns || !r.rolcreaterole || !r.rolinherit || r.rolsuper)
    throw new Error('Connect as the dedicated database owner with NOSUPERUSER CREATEROLE INHERIT.');
  if (r.installed) {
    const { rowCount } = await db.query(`SELECT FROM ${marker} WHERE installer=current_user`);
    if (!rowCount) throw new Error('Reconnect as the original installer.');
    return;
  }
  const { rows: used } = await db.query(
    `
    SELECT nspname AS name FROM pg_namespace WHERE nspname NOT LIKE 'pg_%' AND nspname NOT IN ('public','information_schema')
    UNION SELECT relname FROM pg_class WHERE relnamespace='public'::regnamespace
    UNION SELECT proname FROM pg_proc WHERE pronamespace='public'::regnamespace
    UNION SELECT typname FROM pg_type WHERE typnamespace='public'::regnamespace
    UNION SELECT rolname FROM pg_roles WHERE rolname=ANY($1)`,
    [reserved],
  );
  if (used.length)
    throw new Error('Not a fresh isolated database/cluster. Existing object or role: ' + used[0].name);
  const sql = await readFile(new URL('../deploy/postgres/bootstrap.sql', import.meta.url), 'utf8');
  await inTx(db, async () => {
    await db.query(sql);
    await ensureLedger(db);
    await db.query(`CREATE TABLE ${marker}(installer name PRIMARY KEY);
                   INSERT INTO ${marker} VALUES(current_user)`);
  });
}

async function verifyLogins(db) {
  const { rowCount } = await db.query(`SELECT FROM pg_roles WHERE rolname IN ('app_runtime','app_jobs')
    AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls OR rolinherit)`);
  if (rowCount !== 2) throw new Error('Unsafe or missing web/worker login role.');
}

async function install() {
  const all = await loadMigrations();
  const db = new pg.Client({ connectionString: databaseUrl(), application_name: 'kimia-postgres-install' });
  await db.connect();
  let step = 'preflight';
  try {
    await db.query("SET lock_timeout='5s'");
    if (!(await db.query('SELECT pg_try_advisory_lock(1263095105, 1) AS ok')).rows[0].ok)
      throw new Error('Another Kimia installation is running.');
    await prepare(db);
    const history = await applied(db);
    for (const [i, d] of history.entries()) {
      const m = all[i];
      if (!m || d.version !== m.version || d.checksum !== m.checksum || d.name !== m.name)
        throw new Error('Unexpected migration history at ' + d.version + '. Review before upgrading.');
    }
    for (const m of all.slice(history.length)) {
      step = m.file;
      await inTx(db, async () => {
        // PG16+ requires the very attributes being revoked, even for brand-new roles.
        // Leave those at their default false and verify all flags before committing 0015.
        const logins = m.version === '20261005000015';
        if (
          logins &&
          (await db.query("SELECT FROM pg_roles WHERE rolname IN ('app_runtime','app_jobs')")).rowCount
        )
          throw new Error('Refusing to modify existing cluster logins.');
        // Legacy transfer of service_review_period requires CREATE on its target schema.
        const transfer = m.version === '20261125000002';
        if (transfer) await db.query('GRANT CREATE ON SCHEMA public TO app_definer');
        await db.query(
          logins ? m.upSql.replaceAll(' NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS', '') : m.upSql,
        );
        if (transfer) await db.query('REVOKE CREATE ON SCHEMA public FROM app_definer');
        if (logins) await verifyLogins(db);
        await db.query('INSERT INTO app_meta.schema_migrations(version,name,checksum) VALUES($1,$2,$3)', [
          m.version,
          m.name,
          m.checksum,
        ]);
      });
    }
    step = 'verification';
    await verifyLogins(db);
    const {
      rows: [result],
    } = await db.query(`
      SELECT count(*)::int AS migrations,
        to_regprocedure('app.kimia_first_admin(text,uuid,text)') IS NOT NULL
        AND to_regprocedure('public.kimia_team_board()') IS NOT NULL
        AND to_regprocedure('public.kimia_team_change(text,jsonb)') IS NOT NULL
        AND to_regprocedure('public.support_overview(boolean)') IS NOT NULL
        AND to_regprocedure('public.growth_write(text,integer,jsonb)') IS NOT NULL
        AND to_regprocedure('public.growth_read(text)') IS NOT NULL
        AND NOT has_table_privilege('authenticated','app.growth_journal','SELECT')
        AND to_regprocedure('public.support_portfolio(date)') IS NOT NULL
        AND to_regprocedure('public.support_followup_change(text,date,text,uuid)') IS NOT NULL
        AND EXISTS(SELECT FROM pg_class WHERE oid=to_regclass('app.support_followups') AND relrowsecurity)
        AND NOT has_table_privilege('authenticated','app.support_followups','SELECT')
        AND to_regprocedure('public.local_auth_verify_code(text,text,text,integer)') IS NOT NULL
        AND to_regprocedure('public.local_password_session_live(uuid,uuid)') IS NOT NULL
        AND to_regprocedure('public.local_password_start(uuid,text,text,text,text,text,text)') IS NOT NULL
        AND NOT has_schema_privilege('app_definer','public','CREATE')
        AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p') AND NOT relrowsecurity)
        AND EXISTS(SELECT FROM pg_attribute WHERE attrelid='app.kimia_team'::regclass AND attname='supervisor_id' AND NOT attisdropped)
        AS ready FROM app_meta.schema_migrations`);
    if (result.migrations !== all.length || !result.ready) throw new Error('Database verification failed.');
    console.log(`kimia_postgres_ok · migrations=${all.length} · applied=${all.length - history.length}`);
  } catch (e) {
    throw new Error(step + ': ' + e.message);
  } finally {
    await db.end();
  }
}
install().catch((e) => {
  console.error(e.message);
  process.exitCode = 1;
});
