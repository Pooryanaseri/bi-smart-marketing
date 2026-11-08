// Migration 0164: «چاپگر مجازی». The owner's agents and their hashed tokens, the agent's door (a live agent, its
// token, each receipt once), receipts decided once by a member, and nothing seen by another store.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin'), B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, p) => (await db.query(sql, p)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const sha = (s) => createHash('sha256').update(s).digest('hex');
const receive = (agent, token, body, hash = sha(body)) => asRole(db, 'app_public_actions', () =>
  q1("SELECT public.receive_printed_receipt($1, $2, $3, false, now(), $4) AS r", [agent, sha(token), body, hash])).then((x) => x.r);

test('the owner connects a computer (only the token\'s hash is kept); staff can neither see nor add one', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await q1("INSERT INTO public.printer_agents (seller_id, name, token_hash) VALUES (app.current_seller_id(), 'صندوق ۱', $1) RETURNING id", [sha('secret-token-123456789')]);
    assert.ok(id);
    await claims(tenant(A));
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.printer_agents')).n, 0, 'staff do not see agents');
    await db.query('SAVEPOINT s');
    await assert.rejects(db.query("INSERT INTO public.printer_agents (seller_id, name, token_hash) VALUES (app.current_seller_id(), 'x', $1)", [sha('t')]), /row-level security/);
    await db.query('ROLLBACK TO SAVEPOINT s');
  });
});

test('the agent\'s door: its own token only, each receipt once, nothing after it is cut off', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await q1("INSERT INTO public.printer_agents (seller_id, name, token_hash) VALUES (app.current_seller_id(), 'صندوق', $1) RETURNING id", [sha('right-token-1234567890')]);
    assert.equal((await receive(id, 'right-token-1234567890', 'شال نخی 1 260000\nجمع کل 260000')).status, 'stored');
    assert.equal((await receive(id, 'right-token-1234567890', 'شال نخی 1 260000\nجمع کل 260000')).status, 'duplicate', 'the same receipt again');
    assert.equal((await receive(id, 'wrong-token-1234567890', 'x')).status, 'refused');
    assert.equal((await receive(seedUuid('nope'), 'right-token-1234567890', 'x')).status, 'refused');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.printed_receipts')).n, 1);
    await db.query('UPDATE public.printer_agents SET revoked_at = now() WHERE id = $1', [id]);
    assert.equal((await receive(id, 'right-token-1234567890', 'دیگری')).status, 'refused', 'cut off: nothing more');
    await claims(ownerOf(B));
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.printed_receipts')).n, 0, 'another store sees nothing');
  });
});

test('a member decides a pending receipt once: recorded needs its invoice; set aside; never back', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { id } = await q1("INSERT INTO public.printer_agents (seller_id, name, token_hash) VALUES (app.current_seller_id(), 'صندوق', $1) RETURNING id", [sha('tok-abcdefghijklmnopqrst')]);
    const one = (await receive(id, 'tok-abcdefghijklmnopqrst', 'رسید ۱')).id, two = (await receive(id, 'tok-abcdefghijklmnopqrst', 'رسید ۲')).id;
    await claims(tenant(A));
    const me = tenant(A).sub;
    await db.query('SAVEPOINT s');
    await assert.rejects(db.query("UPDATE public.printed_receipts SET status = 'recorded', decided_by = $2 WHERE id = $1", [one, me]), /recorded_has_invoice/);
    await db.query('ROLLBACK TO SAVEPOINT s');
    assert.equal((await db.query("UPDATE public.printed_receipts SET status = 'ignored', decided_by = $2, decided_at = now() WHERE id = $1", [one, me])).rowCount, 1);
    assert.equal((await db.query("UPDATE public.printed_receipts SET status = 'ignored', decided_by = $2 WHERE id = $1", [one, me])).rowCount, 0, 'decided once');
    await db.query('SAVEPOINT s2');
    await assert.rejects(db.query("UPDATE public.printed_receipts SET status = 'ignored', decided_by = $2 WHERE id = $1", [two, ownerOf(A).sub]), /row-level security/, 'decided in one\'s own name only');
    await db.query('ROLLBACK TO SAVEPOINT s2');
    await db.query('SAVEPOINT s3');
    await assert.rejects(db.query("UPDATE public.printed_receipts SET body = 'دستکاری' WHERE id = $1", [two]), /permission denied/, 'the text is never edited');
    await db.query('ROLLBACK TO SAVEPOINT s3');
  });
});
