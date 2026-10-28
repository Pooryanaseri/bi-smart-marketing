'use client';

import { useEffect, useRef, useState } from 'react';
import { parseVoiceSale } from '@/lib/voice-sale.mjs';
import type { SellOpt } from './form';

// the browser's speech recognition (Chrome/Edge/Safari; absent elsewhere): only what this box uses
interface Recognition { lang: string; interimResults: boolean; maxAlternatives: number; start(): void; stop(): void;
  onresult: ((e: { results: { 0: { transcript: string } }[] }) => void) | null; onend: (() => void) | null; onerror: (() => void) | null }
type RecognitionCtor = new () => Recognition;
export type VoiceResult = ReturnType<typeof parseVoiceSale>;

const fmt = new Intl.NumberFormat('fa-IR');
const PAY_FA: Record<string, string> = { cash: 'نقد', pos: 'کارت‌خوان', bank: 'کارت‌به‌کارت', credit: 'نسیه' };

/**
 * «بگو چه فروختی»: speak (fa-IR, in the browser; nothing recorded or uploaded) or type one sentence — «دو تا شال نخی و
 * یه جوراب، کارت‌خوان» — and the sale form below fills itself. Nothing is recorded until the seller taps «ثبت فروش».
 */
export function VoiceFill({ products, onFill }: { products: SellOpt[]; onFill: (r: VoiceResult) => void }) {
  const [text, setText] = useState('');
  const [listening, setListening] = useState(false);
  const [said, setSaid] = useState<VoiceResult | null>(null);
  const [error, setError] = useState<string | null>(null);
  const rec = useRef<Recognition | null>(null);
  const [Ctor, setCtor] = useState<RecognitionCtor | null>(null);
  useEffect(() => {
    const w = window as unknown as { SpeechRecognition?: RecognitionCtor; webkitSpeechRecognition?: RecognitionCtor };
    const c = w.SpeechRecognition ?? w.webkitSpeechRecognition;
    if (c) setCtor(() => c);
  }, []);

  function apply(sentence: string) {
    const r = parseVoiceSale(sentence, products);
    setSaid(r); setError(r.items.length ? null : 'کالایی از فهرست شما شناخته نشد؛ نام کالا را همان‌طور که در فهرست است بگویید.');
    if (r.items.length || r.pay || r.phone) onFill(r);
  }
  function listen() {
    if (!Ctor) return;
    if (listening) { rec.current?.stop(); return; }
    const r = new Ctor();
    r.lang = 'fa-IR'; r.interimResults = false; r.maxAlternatives = 1;
    r.onresult = (e) => { const t = e.results[0][0].transcript; setText(t); apply(t); };
    r.onend = () => setListening(false);
    r.onerror = () => { setListening(false); setError('صدا شنیده نشد؛ دوباره امتحان کنید یا بنویسید.'); };
    rec.current = r; setListening(true); r.start();
  }

  return (
    <div className="sell-box voice-fill" role="group" aria-labelledby="voice-h">
      <strong id="voice-h">{Ctor ? '🎤 بگویید چه فروختید' : '⌨️ در یک جمله بنویسید چه فروختید'}</strong>
      <div className="inline-form">
        <input value={text} onChange={(e) => setText(e.target.value)} maxLength={300} placeholder="مثلاً: دو تا شال نخی و یه جوراب، کارت‌خوان"
          aria-label="فروش در یک جمله" style={{ flex: 1, minInlineSize: 0 }}
          onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); apply(text); } }} />
        <button type="button" className="btn" onClick={() => apply(text)} disabled={!text.trim()}>پر کن</button>
        {Ctor && <button type="button" className="btn btn-primary" onClick={listen} aria-pressed={listening}>{listening ? 'گوش می‌دهم… (توقف)' : '🎤 بگو'}</button>}
      </div>
      {said && said.items.length > 0 && (
        <p className="muted" role="status" style={{ margin: 0 }}>
          فهمیدم: {said.items.map((i) => `${fmt.format(i.qty)} × ${i.name}`).join('، ')}{said.pay ? ` · ${PAY_FA[said.pay]}` : ''}{said.phone ? ` · ${said.phone}` : ''}.
          فرم پایین پر شد؛ بررسی کنید و «ثبت فروش» را بزنید.
        </p>
      )}
      {said && said.unmatched.length > 0 && <p className="notice" style={{ margin: 0 }}>این‌ها شناخته نشد، دستی اضافه کنید: {said.unmatched.join('، ')}</p>}
      {error && <p className="notice" role="alert" style={{ margin: 0 }}>{error}</p>}
    </div>
  );
}
