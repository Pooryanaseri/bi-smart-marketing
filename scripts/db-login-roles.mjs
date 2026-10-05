#!/usr/bin/env node
// Set the passwords of the least-privilege login roles (migration 0015, review M-05).
//
//   APP_RUNTIME_DB_PASSWORD=... APP_JOBS_DB_PASSWORD=... node scripts/db-login-roles.mjs
//
// Runs with the admin DATABASE_URL. Passwords come only from the environment and
// are never printed. On Supabase you can instead run
//   ALTER ROLE app_runtime PASSWORD '...';  in the SQL editor.
import pg from 'pg';
import { databaseUrl } from './lib/db-guard.mjs';

const ROLES = { app_runtime: 'APP_RUNTIME_DB_PASSWORD', app_jobs: 'APP_JOBS_DB_PASSWORD' };

async function main() {
  const wanted = Object.entries(ROLES).filter(([, v]) => process.env[v]);
  if (wanted.length === 0) {
    console.error(`❌ set ${Object.values(ROLES).join(' and/or ')}`);
    process.exit(2);
  }
  for (const [, v] of wanted) {
    if (process.env[v].length < 24) {
      console.error(`❌ ${v} must be at least 24 characters`);
      process.exit(2);
    }
  }
  const client = new pg.Client({ connectionString: databaseUrl() });
  await client.connect();
  try {
    for (const [role, v] of wanted) {
      const exists = (await client.query('SELECT 1 FROM pg_roles WHERE rolname = $1', [role])).rowCount;
      if (!exists) throw new Error(`role ${role} does not exist — run npm run migrate first`);
      await client.query(`ALTER ROLE ${client.escapeIdentifier(role)} PASSWORD ${client.escapeLiteral(process.env[v])}`);
      console.log(`✓ password set for ${role}`);
    }
  } finally {
    await client.end();
  }
}

main().catch((e) => {
  console.error(`❌ db-login-roles: ${e.message}`);
  process.exit(1);
});
