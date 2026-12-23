import { randomBytes } from 'node:crypto';
import { hashPassword } from './password-auth.mjs';

// The expiry is part of the credential checked by scrypt. Only the verifier is stored.
// This namespace is rejected by ordinary login and password change.
const prefix = 'kimia-activation-v1:';
export const isActivationCredential = (value) => typeof value === 'string' && value.startsWith(prefix);
export function activationCredential(token, now = Date.now()) {
  if (typeof token !== 'string' || !/^\d{13}\.[a-zA-Z0-9_-]{43}$/.test(token)) return null;
  const remaining = Number(token.slice(0, 13)) - now;
  return remaining > 0 && remaining <= 86400000 ? prefix + token : null;
}
export async function issueActivation(label) {
  const token = Date.now() + 86400000 + '.' + randomBytes(32).toString('base64url');
  return { verifier: await hashPassword(prefix + token), invitation: { label, token } };
}
