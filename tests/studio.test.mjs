import test from 'node:test';
import assert from 'node:assert/strict';
import { generate, calendar, angles, media, voices } from '../src/modules/studio/copy.ts';
import { destinations, publish } from '../src/lib/studio-channels.mjs';
const p = { id: 'a', name: 'النگوی موج', category: 'طلا', stock: 4, price: 123456, sold: 6 };
test('Persian drafts respect product, channel, optional price and available stock', () => {
  for (const channel in media)
    for (const kind in angles)
      for (const tone in voices) {
        const r = generate(p, 'ماهرویان', channel, kind, tone, 'یلدا', false);
        assert.equal(r.slides.length, 3);
        assert.ok(r.caption.includes(p.name));
        assert.doesNotMatch(JSON.stringify(r), /تومان|تخفیف|پرفروش|تضمین/);
        assert.match(r.slides.map((s) => s.body).join(' '), /قطر/);
        const sold = generate({ ...p, stock: 0 }, 'ماهرویان', channel, kind, tone, '', true);
        assert.match(sold.caption, /موجود نیست/);
        assert.doesNotMatch(JSON.stringify(sold), /تومان/);
      }
  assert.match(generate(p, 'ماهرویان', 'instagram', 'guide', 'editorial', '', true).caption, /۱۲۳٬۴۵۶ تومان/);
  const days = calendar([{ ...p, stock: null }, p], '2026-12-30', { title: 'جشن', date: '2027-01-02' });
  assert.equal(days[2].intent, 'event');
  assert.equal(days[6].day, '2027-01-05');
  assert.ok(days.every((d) => d.product === p));
});
const token = '12345:example_test',
  env = {
    APP_BASE_URL: 'https://example.org',
    STUDIO_ENABLED: 'true',
    MESSAGING_ENABLED: 'true',
    STUDIO_CHANNELS_JSON: JSON.stringify({
      a: {
        telegram: { destination: '-12345', token },
        bale: { destination: '-12345', token },
        instagram: { destination: '12345', token },
      },
    }),
  };
const item = { channel: 'telegram', destination: '-12345', image: 'YQ==', caption: 'سلام' };
test('Channel binding and closed switches, uncertain sends never retry', async () => {
  assert.deepEqual(destinations('a', env), { telegram: '-12345', instagram: '12345' });
  assert.deepEqual(destinations('a', { ...env, MESSAGING_ENABLED: 'false' }), {});
  let count = 0;
  const fail = async () => {
    count++;
    throw Error(token);
  };
  for (const id of ['b', 'c']) assert.equal((await publish(id, item, env, fail)).state, 'review');
  assert.equal((await publish('a', { ...item, destination: '-67890' }, env, fail)).state, 'review');
  assert.deepEqual(await publish('a', item, env, fail), { state: 'unknown' });
  assert.equal(count, 1);
  for (const channel of ['telegram', 'bale']) {
    const r = await publish(
      'a',
      { ...item, channel },
      { ...env, BALE_ENABLED: 'true' },
      async (url, opts) => {
        assert.equal(opts.body.get('caption'), item.caption);
        assert.equal(opts.body.get('chat_id'), item.destination);
        return Response.json({ ok: true, result: { message_id: 12 } });
      },
    );
    assert.deepEqual(r, { state: 'sent', receipt: '12' });
  }
});
test('Instagram waits for media, publishes once and checks receipt', async () => {
  const paths = [],
    replies = [{ id: '333' }, { status_code: 'IN_PROGRESS' }, { status_code: 'FINISHED' }, { id: '555' }];
  const r = await publish(
    'a',
    { channel: 'instagram', destination: '12345', key: 'one', caption: 'متن' },
    env,
    async (url, o) => {
      paths.push(url);
      assert.ok(!url.includes(token));
      if (paths.length === 1)
        assert.equal(o.body.get('image_url'), 'https://example.org/api/studio-image/one');
      return Response.json(replies.shift());
    },
    async () => {},
  );
  assert.deepEqual(r, { state: 'sent', receipt: '555' });
  assert.equal(paths.length, 4);
  assert.match(paths[3], /media_publish$/);
});
