export function amount(text) {
  const raw = text.replace(/[۰-۹٠-٩]/g, c=>String(c.charCodeAt(0)&15)).replaceAll('٬',',');
  const line = raw.match(/(?:^|\n)[ \t]*قیمت[ \t]*[:：]?[ \t]*([1-9]\d{0,2}(?:,\d{3})+|[1-9]\d*)[ \t]*(تومان|ریال)[ \t]*(?:\n|$)/);
  if (!line || (raw.match(/تومان|ریال|تومن|﷼/g)||[]).length!==1 ||
      (raw.match(/قیمت/g)||[]).length!==1 || /تخفیف|اقساط|پیش.?پرداخت|بیعانه|ارسال|درصد|[%٪]|ناموجود|تمام شد/.test(raw)) return null;
  const price = Number(line[1].replaceAll(',','')) / (line[2]==='ریال'?10:1);
  return Number.isSafeInteger(price) && price>0 && price<=999999999999 ? price : null;
}

// Store only labelled public product fields. Unlabelled numbers are never prices.
export function extractMarketText(text) {
  const clean=String(text).slice(0,6000).replace(/[ي]/g,'ی').replace(/ك/g,'ک')
    .replace(/[۰-۹٠-٩]/g,c=>String(c.charCodeAt(0)&15)).replaceAll('٬',',').replaceAll('\r','');
  const tags={};
  const title=clean.match(/^(?:نام محصول|محصول|نام کالا|کالا|product)\s*[:：][ \t]*([^\n]{2,120})$/im)?.[1]?.trim();
  const item=title && !/[@/]|[0-9]{8,}/.test(title) ? title : null;
  const pct=clean.match(/(?:تخفیف[: ]+(\d{1,2})\s*(?:٪|%|درصد)|(\d{1,2})\s*(?:٪|%|درصد)\s*تخفیف)/);
  if(pct) tags.discount=Number(pct[1]||pct[2]);
  const date=clean.match(/(?:تا|پایان|مهلت)[: ]+((?:14|20)\d\d[/-]\d{1,2}[/-]\d{1,2})/);
  if(date) tags.until=date[1];
  if(/اقساطی|قسطی|اقساط\b/.test(clean)) tags.credit=true;
  if(/ارسال رایگان/.test(clean)) tags.shipping=true;
  if(/هدیه خرید|هدیه با خرید/.test(clean)) tags.gift=true;
  if(/جشنواره/.test(clean)) tags.festival=true;
  if(/ناموجود|اتمام موجودی/.test(clean)) tags.soldOut=true;
  const price=amount(clean.replace(/^price\s*:/gim,'قیمت:').replace(/\b(IRT|TOMAN)\b/gi,'تومان').replace(/\bIRR\b/gi,'ریال'));
  return {item,price,tags};
}
