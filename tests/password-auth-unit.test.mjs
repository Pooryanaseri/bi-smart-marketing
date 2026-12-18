import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { hashPassword, verifyPassword, validPassword } from '../src/lib/password-auth.mjs';
import { accessTokenFor, LOCAL_ISSUER } from '../src/lib/local-auth.mjs';
import { verifyAccessToken } from '../src/lib/session-tokens.mjs';

test('password validation bounds length in code points and bytes', () => {
  assert.equal(validPassword('x'.repeat(14)), false);
  assert.equal(validPassword('الف'.repeat(5)), true);
  assert.equal(validPassword('🚀'.repeat(129)), false);
  assert.equal(validPassword(null), false);
});
test('scrypt with distinct salts, correct and wrong passwords, dummy verifier', async () => {
  const password = 'عبارت عبور امن و طولانی 123';
  const a = await hashPassword(password), b = await hashPassword(password);
  assert.match(a,/^scrypt\$131072\$8\$1\$[a-f0-9]{32}\$[a-f0-9]{64}$/);
  assert.notEqual(a,b);
  assert.equal(await verifyPassword(password,a),true);
  assert.equal(await verifyPassword('wrong password',a),false);
  assert.equal(await verifyPassword(password,null),false);
  assert.equal(await verifyPassword(password,'malformed'),false);
  assert.equal(await verifyPassword('x'.repeat(513),a),false);
  await assert.rejects(hashPassword('short'));
});
test('signed session family survives verification for a team identity and store identity', () => {
  const secret='a'.repeat(40), env={JWT_SECRET:secret}, user=randomUUID(), family=randomUUID();
  for (const claims of [{kimia_team:true},{seller_id:randomUUID(),seller_role:'support'}]) {
    const token=accessTokenFor(user,{...claims,session_family:family},env);
    const v=verifyAccessToken(token,{jwtSecret:secret,issuer:LOCAL_ISSUER});
    assert.equal(v.sub,user); assert.equal(v.session_family,family);
    assert.equal(verifyAccessToken(token,{jwtSecret:'b'.repeat(40),issuer:LOCAL_ISSUER}),null);
  }
  const invalid=accessTokenFor(user,{seller_id:randomUUID(),seller_role:'owner',session_family:'bad'},env);
  assert.equal(verifyAccessToken(invalid,{jwtSecret:secret,issuer:LOCAL_ISSUER}),null);
});
