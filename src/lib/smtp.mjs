// A minimal SMTP client for one plain-text email to one recipient (the login code, 0115), with no dependency:
// what the login needs and nothing else (no attachments, no HTML, no address lists).
//
//   SMTP_URL  smtps://USER:PASS@mail.example.ir:465   TLS from the first byte
//             smtp://USER:PASS@mail.example.ir:587    STARTTLS required before the password
//             smtp://127.0.0.1:2525                   plain, only to localhost (tests, a local relay)
//
// Never sends the password without encryption; an error never contains it.
import net from 'node:net';
import tls from 'node:tls';
import { randomUUID } from 'node:crypto';

const ADDR_RE = /^[^\s<>@,;:"\\]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,}$/;
const TIMEOUT_MS = 15_000;
const isLocal = (h) => h === 'localhost' || h === '127.0.0.1' || h === '::1';

export function parseSmtpUrl(raw) {
  const u = new URL(raw);
  if (u.protocol !== 'smtps:' && u.protocol !== 'smtp:') throw new Error('SMTP_URL must start with smtps:// or smtp://');
  return {
    host: u.hostname, port: Number(u.port) || (u.protocol === 'smtps:' ? 465 : 587), implicitTls: u.protocol === 'smtps:',
    user: decodeURIComponent(u.username), pass: decodeURIComponent(u.password),
  };
}

const b64 = (s) => Buffer.from(s, 'utf8').toString('base64');
const wrap = (s) => s.replace(/.{1,76}/g, '$&\r\n');

/** The message (pure, tested): UTF-8 subject and body, base64, so no line of user text reaches the SMTP stream raw. */
export function buildMessage({ from, to, subject, text, now = new Date(), id = randomUUID() }) {
  for (const a of [from, to]) if (!ADDR_RE.test(a)) throw new Error('invalid email address');
  return [
    `From: <${from}>`, `To: <${to}>`, `Subject: =?UTF-8?B?${b64(subject)}?=`, `Date: ${now.toUTCString()}`,
    `Message-ID: <${id}@${from.split('@')[1]}>`, 'MIME-Version: 1.0', 'Content-Type: text/plain; charset=UTF-8',
    'Content-Transfer-Encoding: base64', '', wrap(b64(text)).trimEnd(), '',
  ].join('\r\n');
}

/** Reads SMTP replies: a multi-line reply ends at "NNN " (a space after the code). */
function replies(socket) {
  let buf = '';
  const waiting = [];
  const lines = [];
  const flush = () => {
    while (waiting.length && lines.length) {
      const i = lines.findIndex((l) => /^\d{3} /.test(l) || /^\d{3}$/.test(l));
      if (i < 0) return;
      const block = lines.splice(0, i + 1);
      waiting.shift().resolve({ code: Number(block[i].slice(0, 3)), text: block.map((l) => l.slice(4)).join(' ') });
    }
  };
  const onData = (d) => {
    buf += d.toString('utf8');
    let n;
    while ((n = buf.indexOf('\r\n')) >= 0) { lines.push(buf.slice(0, n)); buf = buf.slice(n + 2); }
    flush();
  };
  socket.on('data', onData);
  return {
    next: () => new Promise((resolve, reject) => { waiting.push({ resolve, reject }); flush(); }),
    fail: (e) => { while (waiting.length) waiting.shift().reject(e); },
    detach: () => socket.off('data', onData),
  };
}

/**
 * Sends one email. Resolves { ok: true } or { ok: false, error } (never throws, never echoes the password).
 * opts: { url, from, to, subject, text, hostname? }
 */
export async function sendMail({ url, from, to, subject, text, hostname = 'localhost' }) {
  let cfg, socket;
  try {
    cfg = parseSmtpUrl(url);
    const message = buildMessage({ from, to, subject, text });
    // anything but localhost goes encrypted before a word of the message or the password
    cfg.requireStartTls = !cfg.implicitTls && !isLocal(cfg.host);
    socket = await new Promise((resolve, reject) => {
      const s = cfg.implicitTls ? tls.connect({ host: cfg.host, port: cfg.port, servername: cfg.host }) : net.connect({ host: cfg.host, port: cfg.port });
      s.setTimeout(TIMEOUT_MS, () => s.destroy(new Error('timeout')));
      s.once(cfg.implicitTls ? 'secureConnect' : 'connect', () => resolve(s));
      s.once('error', reject);
    });
    let r = replies(socket);
    socket.on('error', (e) => r.fail(e));
    const cmd = async (line, ok) => {
      if (line !== null) socket.write(`${line}\r\n`);
      const rep = await r.next();
      if (!ok.includes(rep.code)) throw new Error(`smtp ${rep.code} after ${line === null ? 'connect' : line.split(' ')[0]}`);
      return rep;
    };
    await cmd(null, [220]);
    let ehlo = await cmd(`EHLO ${hostname}`, [250]);
    if (cfg.requireStartTls) {
      if (!/STARTTLS/i.test(ehlo.text)) throw new Error('the server offers no STARTTLS; use smtps:// (port 465)');
      await cmd('STARTTLS', [220]);
      r.detach();
      socket = await new Promise((resolve, reject) => {
        const t = tls.connect({ socket, servername: cfg.host }, () => resolve(t));
        t.once('error', reject);
      });
      r = replies(socket);
      socket.on('error', (e) => r.fail(e));
      ehlo = await cmd(`EHLO ${hostname}`, [250]);
    }
    if (cfg.user) await cmd(`AUTH PLAIN ${b64(`\0${cfg.user}\0${cfg.pass}`)}`, [235]);
    await cmd(`MAIL FROM:<${from}>`, [250]);
    await cmd(`RCPT TO:<${to}>`, [250, 251]);
    await cmd('DATA', [354]);
    // dot-stuffing: a line that starts with "." gets another (base64 lines never do; headers are fixed)
    await cmd(`${message.replace(/\r\n\./g, '\r\n..')}\r\n.`, [250]);
    socket.write('QUIT\r\n');
    return { ok: true };
  } catch (e) {
    const msg = String(e?.message ?? e);
    return { ok: false, error: cfg?.pass ? msg.split(cfg.pass).join('***') : msg };
  } finally {
    socket?.end();
  }
}
