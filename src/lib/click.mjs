// The short link in a message (migration 0095): which requests count as a customer's click. Pure, unit-tested.
// Link previews and scanners (messengers, mail filters, crawlers) fetch links too; they are redirected but not counted.
const BOT = /bot|crawl|spider|slurp|preview|facebookexternalhit|whatsapp|telegram|skype|slack|discord|curl|wget|python|go-http|java\/|okhttp|headless|lighthouse/i;

/** @param {string} method @param {string | null} userAgent */
export function countsAsClick(method, userAgent) {
  if (method !== 'GET') return false;
  if (!userAgent) return false;
  return !BOT.test(userAgent);
}

export const LINK_CODE = /^[0-9A-Za-z]{10}$/;
