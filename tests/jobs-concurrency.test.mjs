// Nightly jobs work on several stores at once (scale to hundreds of stores): every active store once, each on one
// connection at a time, an error in one store stops no other, and the extra connections are closed.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { activeSellers, forEachSeller, jobConcurrency } from '../scripts/lib/jobs-db.mjs';
import { client } from './helpers.mjs';

test('JOB_CONCURRENCY: 1-16, default 4', () => {
  assert.equal(jobConcurrency({}), 4);
  assert.equal(jobConcurrency({ JOB_CONCURRENCY: '8' }), 8);
  for (const bad of ['0', '17', 'x', '2.5']) assert.equal(jobConcurrency({ JOB_CONCURRENCY: bad }), 4);
});

test('every active store once, at most N connections, an error waits for the rest', async () => {
  const db = client();
  await db.connect();
  try {
    const all = (await activeSellers(db)).map((s) => s.id).sort();
    const seen = [], conns = new Set();
    let busy = 0, peak = 0;
    const n = await forEachSeller(db, async (c, s) => {
      conns.add(c);
      busy++; peak = Math.max(peak, busy);
      // the connection really works (its own session)
      assert.equal((await c.query('SELECT 1 AS one')).rows[0].one, 1);
      await new Promise((r) => setTimeout(r, 20));
      seen.push(s.id);
      busy--;
    }, 3);
    assert.equal(n, all.length);
    assert.deepEqual(seen.sort(), all);
    assert.ok(peak <= 3 && conns.size <= 3);
    assert.ok(conns.has(db), 'the listing connection works too');

    const done = [];
    await assert.rejects(forEachSeller(db, async (c, s) => {
      if (s.id === all[0]) throw new Error('boom');
      await new Promise((r) => setTimeout(r, 20));
      done.push(s.id);
    }, 2), /boom/);
    assert.equal(done.length, all.length - 1, 'the other stores still ran');
    // the listing connection is still usable afterwards
    assert.equal((await db.query('SELECT 2 AS two')).rows[0].two, 2);
  } finally { await db.end(); }
});
