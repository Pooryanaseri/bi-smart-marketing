'use client';

import { useEffect, useMemo, useState } from 'react';
import { useFormStatus } from 'react-dom';
import { quickSaleAction } from '../actions';
import { VoiceFill, type VoiceResult } from './voice';

// One sale in a few taps from the phone (0117). The idempotency key is made once per form: a double tap records once.
export interface SellOpt { id: string; name: string; sale_price: number }
export interface AddonOpt { antecedent_id: string; product_id: string; name: string; price: number; confidence: number; sample_size: number; unit_profit: number }

const fmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const fa = (n: number) => fmt.format(Math.round(n));
const toLatin = (v: string) => v.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
const num = (v: string) => { const x = Number(toLatin(v).replace(/[,،٬\s]/g, '')); return Number.isFinite(x) ? x : 0; };
const newKey = () => (typeof crypto !== 'undefined' && 'randomUUID' in crypto ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`);

const CHANNELS: [string, string][] = [['offline', 'حضوری در فروشگاه'], ['instagram', 'اینستاگرام'], ['telegram', 'تلگرام / پیام‌رسان'],
  ['marketplace', 'بازارچه اینترنتی'], ['referral', 'معرفی دوستان'], ['direct', 'تماس تلفنی'], ['other', 'دیگر']];
const PAYS: [string, string][] = [['cash', 'نقد'], ['pos', 'کارت‌خوان'], ['bank', 'کارت‌به‌کارت'], ['credit', 'نسیه']];

interface Row { product: string; qty: string; price: string }

function Submit({ total }: { total: number }) {
  const { pending } = useFormStatus();
  return <button className="btn btn-primary sell-submit" type="submit" disabled={pending || total <= 0}>{pending ? 'در حال ثبت…' : `ثبت فروش: ${fa(total)} تومان`}</button>;
}

export function QuickSaleForm({ products, addons = [], preselect, defaultChannel }: { products: SellOpt[]; addons?: AddonOpt[]; preselect?: string; defaultChannel: string }) {
  const byId = useMemo(() => new Map(products.map((p) => [p.id, p])), [products]);
  const first = preselect && byId.has(preselect) ? preselect : '';
  const [key] = useState(newKey);
  const [rows, setRows] = useState<Row[]>([{ product: first, qty: '1', price: first ? String(byId.get(first)!.sale_price) : '' }]);
  const [phone, setPhone] = useState(''); const [name, setName] = useState('');
  const [channel, setChannel] = useState(defaultChannel); const [pay, setPay] = useState('cash');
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
  const total = Math.max(0, rows.reduce((s, r) => s + (r.product ? num(r.qty) * num(r.price) : 0), 0) - num(discount));
  // «بگو چه فروختی»: the sentence's rows replace the empty ones; payment and phone only when said
  const fill = (r: VoiceResult) => {
    if (r.items.length) setRows((rs) => [...rs.filter((x) => x.product), ...r.items.map((i) => ({ product: i.product_id, qty: String(i.qty), price: String(i.price) }))]);
    if (r.pay) setPay(r.pay);
    if (r.phone) setPhone(r.phone);
  };
  const set = (i: number, patch: Partial<Row>) => setRows((rs) => rs.map((r, j) => (j === i ? { ...r, ...patch } : r)));
  const payload = JSON.stringify({
    idempotency_key: key, phone, name, channel, pay, consent_sms: consent, discount_amount: discount,
    items: rows.filter((r) => r.product).map((r) => ({ product_id: r.product, quantity: r.qty, unit_price: r.price })),
    addons_shown: shown,
  });

  return (
    <form action={quickSaleAction} className="sell-form">
      <input type="hidden" name="payload" value={payload} />
      <VoiceFill products={products} onFill={fill} />
      <fieldset className="sell-box">
        <legend>چه فروختید؟</legend>
        {rows.map((r, i) => (
          <div key={i} className="sell-row">
            <select aria-label={`کالای ${fa(i + 1)}`} value={r.product} required={i === 0}
              onChange={(e) => set(i, { product: e.target.value, price: e.target.value ? String(byId.get(e.target.value)?.sale_price ?? '') : '' })}>
              <option value="">انتخاب کالا</option>
              {products.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
            </select>
            <label>تعداد<input inputMode="numeric" value={r.qty} onChange={(e) => set(i, { qty: e.target.value })} dir="ltr" /></label>
            <label>قیمت واحد (تومان)<input inputMode="numeric" value={r.price} onChange={(e) => set(i, { price: e.target.value })} dir="ltr" /></label>
            {rows.length > 1 && <button type="button" className="btn" onClick={() => setRows((rs) => rs.filter((_, j) => j !== i))} aria-label="حذف این ردیف">حذف</button>}
          </div>
        ))}
        {tip && (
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
        <label>تخفیف کل فاکتور (تومان، اختیاری)<input inputMode="numeric" value={discount} onChange={(e) => setDiscount(e.target.value)} dir="ltr" /></label>
      </fieldset>

      <fieldset className="sell-box">
        <legend>مشتری (اختیاری، ولی تحلیل‌ها به آن نیاز دارند)</legend>
        <label>شماره همراه<input type="tel" inputMode="tel" autoComplete="off" placeholder="۰۹۱۲۱۲۳۴۵۶۷" value={phone} onChange={(e) => setPhone(e.target.value)} dir="ltr" /></label>
        <label>نام (اگر مشتری تازه است)<input value={name} maxLength={80} onChange={(e) => setName(e.target.value)} /></label>
        <label>از کجا آمده؟
          <select value={channel} onChange={(e) => setChannel(e.target.value)}>{CHANNELS.map(([k, v]) => <option key={k} value={k}>{v}</option>)}</select>
        </label>
        <label className="sell-check">
          <input type="checkbox" checked={consent} onChange={(e) => setConsent(e.target.checked)} disabled={!phone} />
          <span>مشتری خودش گفت پیامک خبر و تخفیف بگیرد</span>
        </label>
        <p className="muted" style={{ margin: 0 }}>شماره را بپرسید: بدون آن، این خرید به هیچ مشتری‌ای وصل نمی‌شود و در تحلیل مشتری‌ها دیده نمی‌شود.</p>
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
    </form>
  );
}
