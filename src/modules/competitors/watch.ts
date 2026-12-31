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

export const relations:Record<string,string>={direct:'مستقیم',indirect:'غیرمستقیم',example:'الگوی یادگیری'};
export function linksForRival(value:string) {
  const rows=value.trim().split(/\s+/).filter(Boolean);
  if (!rows.length || rows.length>10) throw Error('هر بار یک تا ده لینک وارد کنید.');
  const links=rows.map(raw=>{
    const link=marketLink(raw);
    if(!link) throw Error('نشانی عمومی سایت، کانال تلگرام یا صفحه اینستاگرام را بررسی کنید.');
    return link;
  });
  return [...new Map(links.map(l=>[l.url,l])).values()];
}
export function rivalName(s:{rival:string|null;url:string}){
  return s.rival || marketLink(s.url)?.label.slice(0,80) || 'رقیب';
}

type Product={id:string;name:string;sku:string};
export function matches(item:string,products:Product[],industry:string){
  const norm=(x:string)=>x.toLowerCase().replace(/[۰-۹٠-٩]/g,c=>String(c.charCodeAt(0)&15))
    .replaceAll('ي','ی').replaceAll('ك','ک').replaceAll('‌',' ')
    .replace(/(\d)\s*(ml|میلی\s*لیتر|میل|گرم|g)(?![\p{L}\d])/giu,
      (_,n,u)=>n+' '+(['g','گرم'].includes(u)?'g':'ml'))
    .replace(/ادو\s*پرفیوم/g,'edp').replace(/ادو\s*تویلت/g,'edt')
    .replace(/دو\s*شات/g,'دبل').replace(/یک\s*شات/g,'تک')
    .replace(/[^\p{L}\p{N}]+/gu,' ').trim();
  const text=norm(item);
  const features=(x:string)=>new Set(x.split(' ').filter(Boolean));
  const tokens=features(text);
  const variants=industry==='fashion' ? ['xs','xxs','xl','xxl','xxxl','m','l','s','فری','سبز','زرد','طوسی','نقره','طلایی','نارنجی','خاکستری','کرم','صورتی','بنفش','زرشکی','قهوه','سرمه','سورمه','جین','شیری','تیره','روشن','سفید','مشکی','آبی','قرمز'] :
    industry==='cafe'?['کوچک','متوسط','بزرگ','سرد','گرم','تک','دبل','تریپل','یخ','بدون','کم','شکر','رژیمی'] :
    ['edt','edp','پرفیوم','تویلت','میل','ml','گرم','g','چرب','خشک','معمولی','حساس','مختلط','مات','براق','رنگی','بی','بدون','تستر','اکستریت','spf'];
  return products.map(p=>{
    const name=norm(p.name), words=features(name);
    const shared=[...words].filter(x=>tokens.has(x)).length;
    const conflict=[...new Set([...words,...tokens])].some(t=>
      (/\d/.test(t)||variants.includes(t)) && words.has(t)!==tokens.has(t));
    const score=conflict?0:text===name?1:shared>=2?shared/Math.max(tokens.size,words.size):0;
    return {...p,score};
  }).filter(p=>p.score>=0.6).sort((a,b)=>b.score-a.score).slice(0,3);
}
