// Initial, messaging-off pilot only. Never migrate, send messages or change the source.
import { spawnSync } from 'node:child_process';
import pg from 'pg';
import { applied, loadMigrations } from './migrate.mjs';
import { targetProblem } from './restore-check.mjs';
import { isMain } from './lib/is-main.mjs';
export function sameLedger(local, live) {
  return (
    local.length > 0 &&
    local.length === live.length &&
    local.every(
      (m, i) => m.version === live[i].version && m.name === live[i].name && m.checksum === live[i].checksum,
    )
  );
}
function run(file, ...args) {
  const r = spawnSync(process.execPath, ['scripts/' + file + '.mjs', ...args], {
    stdio: 'inherit',
    env: {
      ...process.env,
      OWNER_NOTIFICATIONS_ENABLED: 'false',
      MESSAGING_ENABLED: 'false',
      OPS_ALERT_WEBHOOK_URL: '',
    },
  });
  if (r.status !== 0) throw Error(file + ' failed');
}
async function main() {
  const env = process.env;
  if (!env.DATABASE_URL || !env.RUNTIME_DATABASE_URL || !env.JOBS_DATABASE_URL)
    throw Error('Missing database connections');
  if (env.MESSAGING_ENABLED === 'true' || env.OWNER_NOTIFICATIONS_ENABLED === 'true')
    throw Error('Disable outbound messages for the first pilot');
  const problem = targetProblem(env.DATABASE_URL, env.RESTORE_DATABASE_URL);
  if (problem) throw Error(problem);
  const local = await loadMigrations();
  for (const [url, role] of [
    [env.DATABASE_URL, null],
    [env.RUNTIME_DATABASE_URL, 'app_runtime'],
    [env.JOBS_DATABASE_URL, 'app_jobs'],
  ]) {
    const c = new pg.Client({ connectionString: url });
    await c.connect();
    try {
      await c.query('BEGIN READ ONLY');
      if (!role && !sameLedger(local, await applied(c)))
        throw Error('Database migrations differ from this build');
      const r = (
        await c.query(
          "select current_user as login, to_regclass('public.owner_real_sales') is not null as ready",
        )
      ).rows[0];
      if (!r.ready || (role && role !== r.login)) throw Error('Check database version or login role');
    } finally {
      await c.end();
    }
  }
  run('audit-rls');
  run('restore-check', '--dump-now');
  run('jobs/health-check');
  console.log(
    'Database and restore checks passed. Verify store activation and POS reconciliation before onboarding.',
  );
}
if (isMain(import.meta.url))
  main().catch((e) => {
    console.error(e.message);
    process.exitCode = 1;
  });
