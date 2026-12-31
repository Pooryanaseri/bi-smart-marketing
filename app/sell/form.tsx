'use client';

import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useFormStatus } from 'react-dom';
import { quickSaleAction } from '../actions';
import { VoiceFill, type VoiceResult } from './voice';
import { normalize } from '@/lib/voice-sale.mjs';
import { saleCustomerAction, type BirthdayGift } from './lookup';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

// One sale in a few taps from the phone (0117). The idempotency key is made once per form: a double tap records once.
export interface SellOpt { id: string; name: string; sale_price: number; sku?: string }
export interface AddonOpt { antecedent_id: string; product_id: string; name: string; price: number; confidence: number; sample_size: number; unit_profit: number }

const fmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const fa = (n: number) => fmt.format(Math.round(n));
const toLatin = (v: string) => v.replace(FA_DIGITS, latinDigit);
const num = (v: string) => { const x = Number(toLatin(v).replace(/[,،٬\s]/g, '')); return Number.isFinite(x) ? x : 0; };
const newKey = () => (typeof crypto !== 'undefined' && 'randomUUID' in crypto ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`);

const CHANNELS: [string, string][] = [['', 'نپرسیدم / نامشخص'], ['offline', 'حضوری در فروشگاه'], ['instagram', 'اینستاگرام'], ['telegram', 'تلگرام / پیام‌رسان'],
  ['marketplace', 'بازارچه اینترنتی'], ['referral', 'معرفی دوستان'], ['direct', 'تماس تلفنی'], ['other', 'دیگر']];
const PAYS: [string, string][] = [['cash', 'نقد'], ['pos', 'کارت‌خوان'], ['bank', 'کارت‌به‌کارت'], ['credit', 'نسیه']];

interface Row { product: string; qty: string; price: string }

// A controlled select walks all options on update. Keep unrelated typing out of that path.
const ProductPicker = memo(function ProductPicker({ index, product, options, choose }: {
  index: number; product: string; options: React.ReactNode; choose: (index: number, id: string) => void;
}) {
  return <select aria-label={`کالای ${fa(index + 1)}`} value={product} required={index === 0}
    onChange={(e) => choose(index, e.target.value)}>
    <option value="">انتخاب کالا</option>
    {options}
  </select>;
});

function Submit({ total }: { total: number }) {
  const { pending } = useFormStatus();
  return <button className="btn btn-primary sell-submit" type="submit" disabled={pending || total <= 0}>{pending ? 'در حال ثبت…' : `ثبت فروش: ${fa(total)} تومان`}</button>;
}

export function QuickSaleForm({ products, addons = [], preselect, defaultChannel, pitch = null, pos = false }: { pos?: boolean; products: SellOpt[]; addons?: AddonOpt[]; preselect?: string; defaultChannel: string; pitch?: string | null }) {
  const byId = useMemo(() => new Map(products.map((p) => [p.id, p])), [products]);
  const options = useMemo(() => products.map(p => <option key={p.id} value={p.id}>{p.name}</option>), [products]);
  const first = preselect && byId.has(preselect) ? preselect : '';
  const [full,setFull]=useState(pos);
  const [key] = useState(newKey);
  const [receipt, setReceipt] = useState<{url:string;number:string} | null>(null);
  async function save(form: FormData) {
    const confirmed = await quickSaleAction(form);
    setReceipt(confirmed);
    window.location.replace(confirmed.url);
  }
  const [rows, setRows] = useState<Row[]>([{ product: first, qty: '1', price: first ? String(byId.get(first)!.sale_price) : '' }]);
  const choose = useCallback((index: number, id: string) => {
    const price = id ? String(byId.get(id)?.sale_price ?? '') : '';
    setRows(rs => rs.map((row, i) => i === index ? { ...row, product: id, price } : row));
  }, [byId]);
  const [phone, setPhone] = useState(''); const [name, setName] = useState('');
  const [channel, setChannel] = useState(defaultChannel); const [pay, setPay] = useState('cash');
  const [ceiling,setCeiling]=useState('');
  const [consent, setConsent] = useState(false); const [discount, setDiscount] = useState('');
  // «سؤال طلایی صندوق» (0132): the one add-on with the best expected profit for what is on the sale, not already on it
  const addonBy = useMemo(() => new Map(addons.map((a) => [a.antecedent_id, a])), [addons]);
  const inSale = new Set(rows.map((r) => r.product).filter(Boolean));
  const tip = rows.map((r) => addonBy.get(r.product)).filter((a): a is AddonOpt => Boolean(a) && !inSale.has(a!.product_id) && byId.has(a!.product_id))
    .sort((x, y) => y.confidence * y.unit_profit - x.confidence * x.unit_profit)[0];
  const [shown, setShown] = useState<{ antecedent: string; product: string }[]>([]);
  useEffect(() => {
    if (tip) setShown((s) => (s.some((x) => x.antecedent === tip.antecedent_id && x.product === tip.product_id) ? s : [...s, { antecedent: tip.antecedent_id, product: tip.product_id }]));
  }, [tip]);
  const [offer, setOffer] = useState<{phone:string; gift:BirthdayGift} | null>(null);
  const [picked, setPicked] = useState('');
  const gift = offer?.phone === phone ? offer.gift : null;
  const applied = gift && gift.token === picked ? gift : null;
  const gross = rows.reduce((s, r) => s + (r.product ? num(r.qty) * num(r.price) : 0), 0);
  const base = applied?.coupon ? gross : (applied?.bundle ?? []).reduce((sum, item) => sum + item.price, 0);
  const total = Math.max(0, gross - (applied ? Math.round(base * applied.pct / 100) : num(discount)));
  // «بگو چه فروختی»: the sentence's rows replace the empty ones; payment and phone only when said
  const fill = (r: VoiceResult) => {
    if (r.items.length) setRows((rs) => [...rs.filter((x) => x.product), ...r.items.map((i) => ({ product: i.product_id, qty: String(i.qty), price: String(i.price) }))]);
    if (r.pay) setPay(r.pay);
    if (r.phone) setPhone(r.phone);
  };
  const set = (i: number, patch: Partial<Row>) => setRows((rs) => rs.map((r, j) => (j === i ? { ...r, ...patch } : r)));
  // one product in: one more of it when already on the sale, else a new line at its price (empty lines are replaced)
  const add = (id: string, qty = 1, price?: number) => setRows((rs) => {
    const p = byId.get(id);
    if (!p) return rs;
    const at = rs.findIndex((r) => r.product === id);
    if (at >= 0) return rs.map((r, j) => (j === at ? { ...r, qty: String(num(r.qty) + qty) } : r));
    return [...rs.filter((r) => r.product), { product: id, qty: String(qty), price: String(price ?? p.sale_price) }];
  });
  // a code typed, or read by a barcode scanner (it types the code and presses Enter), or by the phone's camera
  const bySku = useMemo(() => new Map(products.filter((p) => p.sku).map((p) => [toLatin(p.sku!).toUpperCase(), p.id])), [products]);
  const [code, setCode] = useState(''); const [codeMiss, setCodeMiss] = useState('');
  const searchIndex = useMemo(() => products.map(product => ({
    product, label: normalize(product.name), sku: normalize(product.sku ?? ''),
  })), [products]);
  const term = normalize(code);
  const matches = useMemo(() => {
    const hits: typeof searchIndex = [];
    if (term) for (const item of searchIndex) {
      if (item.label.includes(term) || item.sku.includes(term)) hits.push(item);
      if (hits.length === 6) break;
    }
    return hits;
  }, [searchIndex, term]);
  const pick = (id: string) => { add(id); setCode(''); setCodeMiss(''); };
  const takeCode = (raw: string) => {
    const k = toLatin(raw).trim().toUpperCase();
    if (!k) return;
    const id = bySku.get(k);
    if (id) pick(id); else setCodeMiss(raw.trim());
  };
  const [canScan, setCanScan] = useState(false);
  useEffect(() => { setCanScan(typeof window !== 'undefined' && 'BarcodeDetector' in window && !!navigator.mediaDevices?.getUserMedia); }, []);
  const video = useRef<HTMLVideoElement>(null);
  const [scanning, setScanning] = useState(false);
  const scan = async () => {
    type Detector = { detect: (v: HTMLVideoElement) => Promise<{ rawValue: string }[]> };
    const D = (window as unknown as { BarcodeDetector: new () => Detector }).BarcodeDetector;
    let stream: MediaStream | null = null;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } });
      setScanning(true);
      const v = video.current!;
      v.srcObject = stream; await v.play();
      const det = new D();
      for (let t = 0; t < 150; t++) {                          // about 15 seconds
        const found = (await det.detect(v))[0]?.rawValue;
        if (found) { takeCode(found); break; }
        await new Promise((r) => setTimeout(r, 100));
      }
    } catch { setCodeMiss('دوربین در دسترس نیست'); } finally {
      stream?.getTracks().forEach((x) => x.stop());
      setScanning(false);
    }
  };
  // the customer's last purchase, once the mobile is complete
  const [last, setLast] = useState<{ product_id: string; qty: number; price: number }[]>([]);
  useEffect(() => {
    const d = toLatin(phone).replace(/\D/g, '');
    if (!/^(98|0)?9\d{9}$/.test(d)) { setLast([]); return; }
    let live = true;
    setLast([]);
    setOffer(null);
    saleCustomerAction(phone).then(({ gift, items }) => {
      if (!live) return;
      setOffer(gift ? {phone, gift} : null);
      setLast(items.filter(x => byId.has(x.product_id)));
    }).catch(() => {});
    return () => { live = false; };
  }, [phone, byId]);
  const top = products.slice(0, 8);
  const payload = JSON.stringify({
    pos, birthday_token: applied?.token, idempotency_key: key, phone, name, channel, pay, consent_sms: !!phone && consent, discount_amount: discount,
    items: rows.filter((r) => r.product).map((r) => ({ product_id: r.product, quantity: r.qty, unit_price: r.price })),
    addons_shown: shown,
  });

  if (receipt) return (
    <p className="notice" role="status">فروش {receipt.number} ثبت شد. <a href={receipt.url}>مشاهده رسید و ثبت فروش بعدی</a></p>
  );
  return (
    <form action={save} className="sell-form sell-workspace">
      <input type="hidden" name="payload" value={payload} />
      <div className="sell-cart">
        {!pos&&<div className="sale-mode"><strong>{full?'جزئیات فروش':'فروش سریع'}</strong><button type="button" className="btn" aria-expanded={full} onClick={()=>setFull(!full)}>{full?'بازگشت به فروش سریع':'تخفیف و امکانات بیشتر'}</button></div>}
        <div hidden={!full}>
        <VoiceFill products={products} onFill={fill} /></div>
        <fieldset className="sell-box">
          <legend>چه فروختید؟</legend>
          {top.length > 1 && (
            <div className="sell-top" aria-label="پرفروش‌ها">
              {top.map((p) => <button key={p.id} type="button" className="chip" onClick={() => add(p.id)}>{p.name}</button>)}
            </div>
          )}
          {products.length > 0 && (
            <div className="sell-code">
              <label>جست‌وجوی کالا یا اسکن بارکد
                <input value={code} dir="auto" inputMode="text" autoComplete="off" placeholder="نام یا کد کالا"
                  onChange={(e) => { setCode(e.target.value); setCodeMiss(''); }}
                  onKeyDown={(e) => { if (e.key === 'Enter') {
                    e.preventDefault();
                    if (bySku.has(toLatin(code).trim().toUpperCase()) || matches.length === 0) takeCode(code);
                    else if (matches.length === 1) pick(matches[0].product.id);
                    else e.currentTarget.closest('.sell-code')?.querySelector<HTMLButtonElement>('.sell-matches button')?.focus();
                  } }} />
              </label>
              {canScan && bySku.size > 0 && <button type="button" className="btn" onClick={scan} disabled={scanning}>{scanning ? 'در حال خواندن…' : '📷 دوربین'}</button>}
              {matches.length > 0 && <ul className="sell-matches" aria-label="کالاهای پیدا شده">
                {matches.map(({product}) => <li key={product.id}><button type="button" className="btn"
                  onClick={() => pick(product.id)}>{product.name} <small>{product.sku} · {fa(product.sale_price)} تومان</small></button></li>)}
              </ul>}
              {term && !matches.length && !codeMiss && <span className="muted" role="status">کالایی پیدا نشد.</span>}
              {codeMiss && <span className="muted" role="status">کالایی با کد «{codeMiss}» پیدا نشد.</span>}
              <video ref={video} className="sell-video" hidden={!scanning} muted playsInline />
            </div>
          )}
          {rows.map((r, i) => (
            <div key={i} className="sell-row">
              <ProductPicker index={i} product={r.product} options={options} choose={choose} />
              <label>تعداد<input inputMode="numeric" value={r.qty} onChange={(e) => set(i, { qty: e.target.value })} dir="ltr" /></label>
              <label>قیمت واحد (تومان)<input inputMode="numeric" value={r.price} onChange={(e) => set(i, { price: e.target.value })} dir="ltr" /></label>
              {rows.length > 1 && <button type="button" className="btn" onClick={() => setRows((rs) => rs.filter((_, j) => j !== i))} aria-label="حذف این ردیف">حذف</button>}
            </div>
          ))}
          {tip&&<details><summary>بررسی بودجه خرید</summary><label>سقف اعلامی، تومان · فقط همین فاکتور<input inputMode="numeric" value={ceiling} onChange={e=>setCeiling(e.target.value)}/></label>
          {ceiling&&num(ceiling)<total+tip.price&&<small>افزودن این کالا از سقف اعلامی بیشتر می‌شود.</small>}</details>}
          {tip && tip.unit_profit>0 && (!ceiling||num(ceiling)>=total+tip.price) && (
            <div className="till-tip" role="note">
              <span>
                💡 {fa(tip.confidence * 100)}٪ کسانی که «{byId.get(tip.antecedent_id)?.name}» خریدند، «{tip.name}» هم برداشتند. بپرسید؛
                هر عدد {fa(tip.unit_profit)} تومان سود دارد.
              </span>
              <button type="button" className="btn btn-primary" onClick={() => setRows((rs) => [...rs.filter((r) => r.product), { product: tip.product_id, qty: '1', price: String(tip.price) }])}>
                + افزودن
              </button>
            </div>
          )}
          <button type="button" className="btn" onClick={() => setRows((rs) => [...rs, { product: '', qty: '1', price: '' }])}>+ کالای دیگر</button>
          {gift && <label><input type="checkbox" checked={Boolean(applied)} onChange={e => {
            setPicked(e.target.checked ? gift.token : '');
            if (e.target.checked && !gift.coupon && gift.bundle) {
              const bundle = gift.bundle;
              setRows(rs => [...rs.filter(r => r.product && !bundle.some(i => i.id === r.product)),
                ...bundle.map(i => ({product:i.id, qty:rs.find(r => r.product === i.id)?.qty || '1', price:String(i.price)}))]);
            }
          }}/> اعمال هدیه تولد · {fa(gift.pct)}٪ · {gift.coupon ? 'تخفیف خرید' : gift.bundle?.map(i => i.name).join(' + ')}</label>}
          {(full||discount||applied)&&<label>تخفیف کل فاکتور (تومان، اختیاری)<input inputMode="numeric" disabled={Boolean(applied)} value={applied ? String(Math.round(base * applied.pct / 100)) : discount} onChange={(e) => setDiscount(e.target.value)} dir="ltr" /></label>}
        </fieldset>
      </div>
      <div className="sell-checkout">
        <fieldset className="sell-box">
          <legend>{pos ? 'فروش نقدی مهمان · نام و تلفن را خالی بگذارید' : 'مشتری (اختیاری، ولی تحلیل‌ها به آن نیاز دارند)'}</legend>
          <label>شماره همراه<input type="tel" required={pay==='credit'||!!name.trim()} inputMode="tel" autoComplete="off" placeholder="۰۹۱۲۱۲۳۴۵۶۷" value={phone} onChange={(e) => setPhone(e.target.value)} dir="ltr" /></label>
          {last.length > 0 && (
            <button type="button" className="btn" onClick={() => last.forEach((x) => add(x.product_id, x.qty, x.price))}>
              🔁 تکرار خرید قبلی این مشتری ({fa(last.length)} قلم)
            </button>
          )}
          {(full||phone||name)&&<label>نام (اگر مشتری تازه است)<input value={name} maxLength={80} onChange={(e) => setName(e.target.value)} /></label>}
          {(full||phone||consent||channel!==defaultChannel)&&<>
          <label>مشتری جدید چطور آشنا شد؟ (اختیاری)
            <select value={channel} onChange={(e) => setChannel(e.target.value)}>{CHANNELS.map(([k, v]) => <option key={k} value={k}>{v}</option>)}</select>
          </label>
          <label className="sell-check">
            <input type="checkbox" checked={consent} onChange={(e) => setConsent(e.target.checked)} disabled={!phone} />
            <span>مشتری خودش گفت پیامک خبر و تخفیف بگیرد</span>
          </label>
          {/* what the store really gives for the number (lib/counter-pitch.mjs): the customer's own reason to say it */}
          {pitch && !phone && <p className="sell-pitch" style={{ margin: 0 }}>💬 بگویید: «{pitch}»</p>}
          <p hidden={pos} className="muted" style={{ margin: 0 }}>شماره را بپرسید: بدون آن، این خرید به هیچ مشتری‌ای وصل نمی‌شود و در تحلیل مشتری‌ها دیده نمی‌شود.</p></>}
        </fieldset>

        <fieldset className="sell-box">
          <legend>پرداخت</legend>
          <div className="sell-pay" role="radiogroup" aria-label="روش پرداخت">
            {PAYS.map(([k, v]) => (
              <label key={k} className={`sell-pay-opt${pay === k ? ' on' : ''}`}>
                <input type="radio" name="pay-ui" value={k} checked={pay === k} onChange={() => setPay(k)} />{v}
              </label>
            ))}
          </div>
          {pay === 'credit' && !phone && <p className="notice danger-notice" style={{ margin: 0 }}>برای نسیه، شماره مشتری لازم است.</p>}
        </fieldset>
        <Submit total={total} />
      </div>
    </form>
  );
}
