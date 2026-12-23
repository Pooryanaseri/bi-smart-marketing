import test from 'node:test';
import assert from 'node:assert/strict';
import { issueActivation, activationCredential, isActivationCredential } from '../src/lib/activation.mjs';
import { verifyPassword } from '../src/lib/password-auth.mjs';
test('invite is time-limited, distinct from a login password and bound to the exact expiry', async () => {
  const {
    invitation: { token },
    verifier,
  } = await issueActivation('test');
  const end = Number(token.split('.')[0]);
  assert.equal(activationCredential(token, end), null);
  assert.equal(activationCredential('bad'), null);
  assert.equal(activationCredential(token, end - 86400001), null);
  assert.ok(isActivationCredential(activationCredential(token)));
  assert.equal(await verifyPassword(token, verifier), false);
  assert.equal(await verifyPassword(activationCredential(token, end - 1), verifier), true);
  const tampered = token.replace(String(end), String(end - 100));
  assert.equal(await verifyPassword(activationCredential(tampered, end - 101), verifier), false);
});
