// Password hashing without native/npm dependencies. OWASP scrypt parameters; 128 MiB per operation.
import { randomBytes, scrypt, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';
const derive = promisify(scrypt);
const options = { N: 131072, r: 8, p: 1, maxmem: 160 * 1024 * 1024 };
const format = /^scrypt\$131072\$8\$1\$([a-f0-9]{32})\$([a-f0-9]{64})$/;
const dummy = 'scrypt$131072$8$1$' + '0'.repeat(32) + '$' + '0'.repeat(64);
let active = 0;
export function validPassword(p) { return typeof p === 'string' && [...p].length >= 15 && Buffer.byteLength(p, 'utf8') <= 512; }
async function key(password, salt) {
  // Bound memory even across concurrent accounts. Reject rather than queue unbounded work.
  if (active >= 2) throw new Error('password verifier busy');
  active++;
  try { return await derive(password, Buffer.from(salt, 'hex'), 32, options); }
  finally { active--; }
}
export async function hashPassword(p) {
  if (!validPassword(p)) throw new Error('invalid password length');
  const salt = randomBytes(16).toString('hex');
  return `scrypt$131072$8$1$${salt}$${(await key(p, salt)).toString('hex')}`;
}
export async function verifyPassword(p, encoded) {
  if (typeof p !== 'string' || Buffer.byteLength(p, 'utf8') > 512) return false;
  const m = format.exec(encoded ?? '') ?? format.exec(dummy);
  const matches = timingSafeEqual(await key(p, m[1]), Buffer.from(m[2], 'hex'));
  return Boolean(encoded && format.test(encoded) && matches);
}
