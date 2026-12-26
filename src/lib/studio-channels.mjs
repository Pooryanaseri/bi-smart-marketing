export function destinations(seller, env = process.env) {
  const result = {};
  if (env.STUDIO_ENABLED !== 'true' || env.MESSAGING_ENABLED !== 'true') return result;
  try {
    const cfg = JSON.parse(env.STUDIO_CHANNELS_JSON)[seller];
    for (const c of ['telegram', 'bale', 'instagram']) {
      const row = cfg?.[c];
      if (
        typeof row?.token !== 'string' ||
        typeof row.destination !== 'string' ||
        !/^[-A-Za-z0-9_:|.]{12,512}$/.test(row.token)
      )
        continue;
      if (c === 'bale' && env.BALE_ENABLED !== 'true') continue;
      if (c === 'instagram') {
        if (!/^\d{5,32}$/.test(row.destination) || !/^https:\/\/[a-z0-9.-]+\/?$/i.test(env.APP_BASE_URL))
          continue;
      } else if (!/^-\d{4,24}$/.test(row.destination)) continue;
      result[c] = row.destination;
    }
  } catch {}
  return result;
}
export async function publish(
  seller,
  item,
  env = process.env,
  request = fetch,
  pause = (ms) => new Promise((r) => setTimeout(r, ms)),
) {
  const { channel, destination, caption } = item;
  const allowed = destinations(seller, env);
  if (!Object.hasOwn(allowed, channel) || allowed[channel] !== destination) return { state: 'review' };
  const { token } = JSON.parse(env.STUDIO_CHANNELS_JSON)[seller][channel];
  let started = false;
  const rejected = { state: 'rejected' },
    unknown = { state: 'unknown' };
  async function send(url, opts) {
    const r = await request(url, { ...opts, signal: AbortSignal.timeout(15000), redirect: 'error' });
    const data = await r.json();
    if (r.status >= 500) throw Error();
    return r.ok ? data : null;
  }
  try {
    let receipt;
    if (channel === 'instagram') {
      if (!item.key) return { state: 'review' };
      const graph = (path, params) =>
        send('https://graph.instagram.com/v27.0/' + path, {
          headers: { Authorization: 'Bearer ' + token },
          ...(params ? { method: 'POST', body: new URLSearchParams(params) } : {}),
        });
      const created = await graph(destination + '/media', {
        image_url: new URL('/api/studio-image/' + item.key, env.APP_BASE_URL).href,
        caption,
      });
      if (!/^\d+$/.test(created?.id)) return rejected;
      for (let n = 0; n < 12; n++) {
        await pause(5000);
        const poll = await graph(created.id + '?fields=status_code');
        if (poll?.status_code === 'FINISHED') {
          started = true;
          const post = await graph(destination + '/media_publish', { creation_id: created.id });
          if (!post) return rejected;
          receipt = post.id;
          break;
        }
        if (poll?.status_code !== 'IN_PROGRESS') return rejected;
      }
      if (!started) return rejected;
    } else {
      const data = new FormData();
      data.set('chat_id', destination);
      data.set('caption', caption);
      data.set('photo', new Blob([Buffer.from(item.image, 'base64')], { type: 'image/jpeg' }), 'post.jpg');
      const host = channel === 'telegram' ? 'api.telegram.org' : 'tapi.bale.ai';
      started = true;
      const result = await send('https://' + host + '/bot' + token + '/sendPhoto', {
        method: 'POST',
        body: data,
      });
      if (!result || result.ok === false) return rejected;
      receipt = result.ok && result.result?.message_id;
    }
    return /^\d{1,96}$/.test(String(receipt)) && Number(receipt) > 0
      ? { state: 'sent', receipt: String(receipt) }
      : unknown;
  } catch {
    return started ? unknown : rejected;
  }
}
