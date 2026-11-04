// The demo login's access code (0156), compared after the same normalising on both sides: spaces and quotes around
// it (pasted into the hosting panel as "…"), Persian or Arabic digits, Arabic ي/ك, zero-width marks, letter case.
// A demo code is a presenter's convenience, not a password: forgiving beats «wrong code». Tested in demo-login.test.
import { toLatinDigits } from './digits.mjs';

export const normalizeCode = (v) => toLatinDigits(v).trim().replace(/^["'«»“”]+|["'«»“”]+$/g, '').trim()
  .replace(/ي/g, 'ی').replace(/ك/g, 'ک').replace(/[‌‎‏]/g, '').toLowerCase();
