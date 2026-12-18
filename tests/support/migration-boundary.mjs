// Password and portfolio explicitly forbid downgrades even with --allow-data-loss.
// Exercise those migrations in a transaction on top of the reversible prefix.
// Never override a production rollback guard or change an installed checksum.
import assert from 'node:assert/strict';
import { loadMigrations, applied, inTx } from '../../scripts/migrate.mjs';
import { client } from '../helpers.mjs';
import { isLocalDatabase } from '../../scripts/lib/db-guard.mjs';

export async function reversibleFixture(url) {
  assert.ok(
    url === process.env.TEST_MIGRATIONS_DATABASE_URL && isLocalDatabase(url) && url !== process.env.DATABASE_URL,
  );
  const db = client(url);
  await db.connect();
  try {
    assert.equal((await applied(db)).length, 0);
    const all = await loadMigrations();
    const cut = all.findIndex((m) => m.version === '20261217000001');
    assert.ok(cut > 0);
    for (const m of all.slice(0, cut))
      await inTx(db, async () => {
        await db.query(m.upSql);
        await db.query('INSERT INTO app_meta.schema_migrations(version,name,checksum) VALUES($1,$2,$3)', [
          m.version,
          m.name,
          m.checksum,
        ]);
      });
    await db.query('BEGIN');
    try {
      for (const m of all.slice(cut)) {
        await db.query(m.upSql);
        if (['20261217000001', '20261217000002'].includes(m.version)) {
          await db.query('SAVEPOINT protected_version');
          await db.query("SET LOCAL migrate.allow_data_loss='on'");
          await assert.rejects(db.query(m.downSql), /Restore the pre-password backup|Back up support followups/);
          await db.query('ROLLBACK TO protected_version');
        }
      }
      for (const m of all.slice(cut + 2).reverse()) await db.query(m.downSql);
      assert.equal((await db.query("SELECT to_regclass('app.growth_journal') AS t")).rows[0].t, null);
      for (const m of all.slice(cut + 2)) await db.query(m.upSql);
      assert.ok((await db.query("SELECT to_regclass('app.growth_journal') AS t")).rows[0].t);
    } finally {
      await db.query('ROLLBACK');
    }
  } finally {
    await db.end();
  }
}
