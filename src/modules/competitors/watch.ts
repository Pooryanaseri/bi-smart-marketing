import { isIP } from 'node:net';

export function marketLink(value: string) {
  const raw = value.trim();
  if (!raw || raw.length > 1000 || /[\s\\@]/.test(raw)) return null;
  let u: URL;
  try { u = new URL(raw.includes('://') ? raw : 'https://' + raw); } catch { return null; }
  const h = u.hostname.replace(/^www\./, '');
  if (u.protocol !== 'https:' || u.port || u.username || u.password || isIP(h) ||
    !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(h) ||
    /\.(local|internal|localhost|invalid|onion|test)$/.test(h)) return null;
  if (['t.me','telegram.me'].includes(h)) {
    const name = u.pathname.match(/^\/(?:s\/)?([a-z][a-z0-9_]{4,31})(?:\/[1-9]\d*)?\/?$/i)?.[1].toLowerCase();
    if (!name || /^(joinchat|share|proxy|socks|login|addstickers|addlist|invoice|confirmphone|boost|contact|giftcode|[a-z0-9_]+bot)$/.test(name)) return null;
    return {kind:'telegram', url:'https://t.me/'+name, label:'@'+name};
  }
  if (h === 'instagram.com' || h === 'm.instagram.com') {
    const name = u.pathname.match(/^\/([a-z0-9_][a-z0-9_.]{0,29})\/?$/i)?.[1].toLowerCase();
    if (!name || name.endsWith('.') || name.includes('..') || /^(p|stories|reels?|direct|accounts|explore|share|tv|about)$/.test(name)) return null;
    return {kind:'instagram', url:'https://www.instagram.com/'+name+'/', label:'@'+name};
  }
  if (/(^|\.)(t\.me|telegram\.me|telegram\.org|instagram\.com)$/.test(h)) return null;
  u.hash = '';
  for (const key of [...u.searchParams.keys()]) {
    if (/token|secret|auth|pass|session|signature|^key$|^code$/i.test(key)) return null;
    if (/^utm_|^(fbclid|gclid|igsh)$/i.test(key)) u.searchParams.delete(key);
  }
  if (u.href.length > 1000) return null;
  return {kind:'web',url:u.href,label:h};
}

export const observations: Record<string,string> = {
  discount:'تخفیف', shipping:'ارسال رایگان', gift:'هدیه خرید', bundle:'فروش بسته‌ای',
  collection:'کالکشن تازه', sample:'تستر یا نمونه عطر', stock:'شارژ مجدد', menu:'منوی تازه', hours:'پیشنهاد ساعتی',
};
export function choices(industry: string) {
  const extra = industry === 'fashion' ? ['collection','stock'] : industry === 'beauty' ? ['sample','stock'] :
    industry === 'cafe' ? ['menu','hours'] : ['stock'];
  return [...extra,'discount','shipping','gift','bundle'];
}
