#!/usr/bin/env node
// Kimia «چاپگر مجازی» agent (migration 0164). Runs on the shop's computer next to its sales software.
//
// The sales software prints its receipt to a printer named, say, «Kimia» whose port is this agent
// (Windows: Standard TCP/IP port 127.0.0.1, RAW, 9100). The agent:
//   1. passes every byte on to the real receipt printer (--forward host:port, or --forward-share \\localhost\Share),
//      so the paper receipt prints exactly as before;
//   2. reads the receipt's text (ESC/POS commands removed; UTF-8 or Windows-1256) and sends it to Kimia;
//   3. keeps what it could not send in an outbox folder and sends it later (each receipt once: the hash is its key).
// Kimia never records a receipt by itself: a person confirms each one in «ثبت فروش ← رسیدهای چاپگر».
// A receipt printed as a picture (no text in it) is reported as such: its text cannot be read.
//
//   node kimia-printer-agent.mjs --url https://<app> --agent <id> --token <token> [--port 9100]
//        [--forward 192.168.1.50:9100 | --forward-share \\localhost\ReceiptPrinter] [--outbox ./kimia-outbox]
//   node kimia-printer-agent.mjs ... --file receipt.txt     # send one text file once (a test)
//
// Needs Node.js 18 or newer. No other package. The token is a secret: keep it in this computer only.
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';

/** ESC/POS bytes -> the printable bytes, and whether a picture (raster) was in the job. */
export function stripEscPos(buf) {
  const out = [];
  let image = false;
  const b = buf;
  for (let i = 0; i < b.length; i++) {
    const c = b[i];
    if (c === 0x1b) {                      // ESC
      const k = b[i + 1];
      if (k === 0x2a) {                    // ESC * m nL nH d...: bit image
        const m = b[i + 2], n = b[i + 3] + 256 * b[i + 4];
        i += 4 + n * (m === 32 || m === 33 ? 3 : 1); image = true; continue;
      }
      if (k === 0x40) { i += 1; continue; }                 // ESC @
      if (k === 0x70) { i += 4; continue; }                 // ESC p m t1 t2 (drawer)
      i += 2; continue;                                     // ESC x n
    }
    if (c === 0x1d) {                      // GS
      const k = b[i + 1];
      if (k === 0x76 && b[i + 2] === 0x30) {                // GS v 0 m xL xH yL yH d...: raster
        const x = b[i + 4] + 256 * b[i + 5], y = b[i + 6] + 256 * b[i + 7];
        i += 7 + x * y; image = true; continue;
      }
      if (k === 0x28) { const n = b[i + 3] + 256 * b[i + 4]; i += 4 + n; continue; }   // GS ( fn pL pH ...
      if (k === 0x6b) {                                     // GS k m ...: barcode
        const m = b[i + 2];
        if (m <= 6) { i += 2; while (i + 1 < b.length && b[i + 1] !== 0) i++; i++; } else { i += 3 + b[i + 3]; }
        continue;
      }
      if (k === 0x56) { i += (b[i + 2] === 65 || b[i + 2] === 66) ? 3 : 2; continue; }  // GS V cut
      if (k === 0x4c || k === 0x57) { i += 3; continue; }   // GS L / GS W
      i += 2; continue;
    }
    if (c === 0x1c) { i += 1; continue; }  // FS x
    if (c === 0x10) { i += 2; continue; }  // DLE EOT n / DLE ENQ n
    if (c === 0x0a || c === 0x09) { out.push(c); continue; }
    if (c < 0x20 || c === 0x7f) continue;
    out.push(c);
  }
  return { bytes: Uint8Array.from(out), image };
}

/** The receipt's text: UTF-8 when the bytes are valid UTF-8, else Windows-1256 (Persian printers' usual code page). */
export function decodeReceipt(buf) {
  const { bytes, image } = stripEscPos(buf);
  let text;
  try { text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); } catch { text = new TextDecoder('windows-1256').decode(bytes); }
  text = text.replace(/[ \t]+\n/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  const letters = (text.match(/[\p{L}\p{N}]/gu) ?? []).length;
  return { text, image_only: image && letters < 10, image };
}

function args(argv) {
  const o = {};
  for (let i = 0; i < argv.length; i++) if (argv[i].startsWith('--')) { const k = argv[i].slice(2); o[k] = argv[i + 1] && !argv[i + 1].startsWith('--') ? argv[++i] : true; }
  return o;
}

async function send(cfg, job) {
  const res = await fetch(`${cfg.url.replace(/\/$/, '')}/api/agent/receipts`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${cfg.token}`, 'x-kimia-agent': cfg.agent },
    body: JSON.stringify(job), signal: AbortSignal.timeout(20_000),
  });
  if (res.status >= 400 && res.status < 500 && res.status !== 429) {
    // refused for good (wrong token, revoked agent, bad input): kept aside, not retried for ever
    throw Object.assign(new Error(`refused: HTTP ${res.status} ${await res.text().catch(() => '')}`.slice(0, 300)), { final: true });
  }
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
}

function keep(cfg, job, dir = cfg.outbox) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, `${job.hash}.json`), JSON.stringify(job));
}

async function flushOutbox(cfg) {
  if (!fs.existsSync(cfg.outbox)) return;
  for (const f of fs.readdirSync(cfg.outbox).filter((x) => x.endsWith('.json'))) {
    const p = path.join(cfg.outbox, f);
    try {
      await send(cfg, JSON.parse(fs.readFileSync(p, 'utf8')));
      fs.unlinkSync(p); console.log(`sent later: ${f}`);
    } catch (e) {
      if (e.final) { keep(cfg, JSON.parse(fs.readFileSync(p, 'utf8')), path.join(cfg.outbox, 'refused')); fs.unlinkSync(p); console.error(`${f}: ${e.message}`); }
      else return;   // still offline: try again next round
    }
  }
}

function forward(cfg, data) {
  if (cfg.forward) {
    const [host, port] = String(cfg.forward).split(':');
    const s = net.connect(Number(port || 9100), host, () => s.end(data));
    s.on('error', (e) => console.error(`printer ${cfg.forward}: ${e.message}`));
  } else if (cfg['forward-share']) {
    fs.writeFile(cfg['forward-share'], data, (e) => e && console.error(`printer ${cfg['forward-share']}: ${e.message}`));
  }
}

async function handle(cfg, data) {
  forward(cfg, data);                                   // the paper receipt first, whatever happens next
  const r = decodeReceipt(data);
  if (!r.text && !r.image_only) return;
  const job = { printed_at: new Date().toISOString(), text: r.text.slice(0, 20000), image_only: r.image_only,
    hash: createHash('sha256').update(data).update(String(Date.now())).digest('hex') };
  try { await send(cfg, job); console.log(`receipt sent (${r.image_only ? 'picture only' : `${r.text.length} chars`})`); }
  catch (e) { if (e.final) console.error(e.message); else { keep(cfg, job); console.error(`kept for later: ${e.message}`); } }
}

async function main() {
  const a = args(process.argv.slice(2));
  const cfg = { url: a.url ?? process.env.KIMIA_URL, agent: a.agent ?? process.env.KIMIA_AGENT, token: a.token ?? process.env.KIMIA_AGENT_TOKEN,
    port: Number(a.port ?? 9100), forward: a.forward, 'forward-share': a['forward-share'], outbox: a.outbox ?? path.resolve('kimia-outbox') };
  if (!cfg.url || !cfg.agent || !cfg.token) { console.error('needed: --url, --agent and --token (from Kimia: ثبت فروش ← رسیدهای چاپگر)'); process.exit(2); }
  if (a.file) { await handle({ ...cfg, forward: null, 'forward-share': null }, fs.readFileSync(a.file)); return; }
  setInterval(() => flushOutbox(cfg).catch(() => {}), 60_000);
  const server = net.createServer((sock) => {
    const chunks = [];
    sock.setTimeout(5000, () => sock.end());            // a job without an end: taken as finished after 5 s of silence
    sock.on('data', (d) => chunks.push(d));
    sock.on('close', () => { const data = Buffer.concat(chunks); if (data.length) handle(cfg, data).catch((e) => console.error(e.message)); });
    sock.on('error', () => {});
  });
  server.listen(cfg.port, '127.0.0.1', () => console.log(`Kimia printer agent: listening on 127.0.0.1:${cfg.port}; ${cfg.forward || cfg['forward-share'] ? `forwarding to ${cfg.forward ?? cfg['forward-share']}` : 'NOT forwarding to a printer (no --forward)'}`));
  flushOutbox(cfg).catch(() => {});
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
