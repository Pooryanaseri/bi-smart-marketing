'use client';
import { useEffect, useRef, useState } from 'react';

interface Action { label: string; href: string }
interface Turn { role: 'user' | 'assistant'; text: string; actions?: Action[] }
// the browser's speech recognition (Chrome/Edge/Safari; absent elsewhere): only what this page uses
interface Recognition { lang: string; interimResults: boolean; maxAlternatives: number; start(): void; stop(): void;
  onresult: ((e: { results: { 0: { transcript: string; confidence: number } }[] }) => void) | null; onend: (() => void) | null; onerror: (() => void) | null }
type RecognitionCtor = new () => Recognition;

const QUICK = ['چی بفروشم؟', 'به کی زنگ بزنم؟', 'چی سفارش بدم؟', 'کارهای امروز', 'چرا فروش ۷ روز اخیر کم شد؟', 'نرخ خرید دوم چقدر است؟', 'کالاهای پرفروش ۷ روز اخیر کدامند؟'];

/**
 * The chat: typed or spoken questions (Web Speech API, fa-IR; nothing is recorded or uploaded, only the recognised text
 * is sent), the answer shown and, if the owner wants, read aloud (speechSynthesis).
 */
export function AssistantChat({initialQuestion,owner}: {initialQuestion:string;owner?:boolean}) {
  const [turns, setTurns] = useState<Turn[]>([]);
  const [text, setText] = useState(initialQuestion);
  const [busy, setBusy] = useState(false);
  const [listening, setListening] = useState(false);
  const [speak, setSpeak] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const rec = useRef<Recognition | null>(null);
  // speech recognition exists only in some browsers: found after hydration so the server and first client render match
  const [Ctor, setCtor] = useState<RecognitionCtor | null>(null);
  useEffect(() => {
    const w = window as unknown as { SpeechRecognition?: RecognitionCtor; webkitSpeechRecognition?: RecognitionCtor };
    const c = w.SpeechRecognition ?? w.webkitSpeechRecognition;
    if (c) setCtor(() => c);
  }, []);

  async function ask(message: string, input: { mode: 'text' | 'voice'; transcript_confidence?: number }) {
    const q = message.trim();
    if (!q || busy) return;
    setBusy(true); setError(null); setText('');
    const history = turns;
    setTurns([...history, { role: 'user', text: q }]);
    try {
      const res = await fetch('/api/v1/assistant/chat', {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ message: q, history: history.slice(-6).map(({role, text}) => ({role, text})), input: { ...input, lang: 'fa-IR' } }),
      });
      const j = await res.json();
      if (!res.ok) throw new Error([j?.error?.message ?? 'دریافت پاسخ ممکن نشد', j?.error?.request_id && 'شناسه پیگیری ' + j.error.request_id].filter(Boolean).join(' · '));
      setTurns((t) => [...t, { role: 'assistant', text: j.data.reply + (['model_unavailable', 'model_rate_limited', 'invalid_answer'].includes(j.data.fallback_reason) ? '\nپاسخ جایگزین کیمیا نمایش داده شد.' : ''), actions: j.data.actions ?? [] }]);
      if (speak && 'speechSynthesis' in window) {
        const u = new SpeechSynthesisUtterance(j.data.speak.text);
        u.lang = j.data.speak.lang;
        window.speechSynthesis.speak(u);
      }
    } catch (e) {
      setText(q);
      setTurns(history);
      setError((e as Error).message || 'جواب نیامد؛ دوباره بپرس.');
    } finally {
      setBusy(false);
    }
  }

  function listen() {
    if (!Ctor) return;
    if (listening) { rec.current?.stop(); return; }
    const r = new Ctor();
    r.lang = 'fa-IR'; r.interimResults = false; r.maxAlternatives = 1;
    r.onresult = (e) => { const a = e.results[0][0]; void ask(a.transcript, { mode: 'voice', transcript_confidence: a.confidence }); };
    r.onend = () => setListening(false);
    r.onerror = () => { setListening(false); setError('صدا شنیده نشد؛ دوباره امتحان کنید یا بنویسید.'); };
    rec.current = r; setListening(true); r.start();
  }

  return (
    <section className="card assistant" aria-label="گفت‌وگو با کیمیاگر">
      <div className="card-body" style={{ display: 'grid', gap: 10 }}>
        <div className="assistant-quick">
          {(owner ? ['مربی رشد، برنامه جبران امروز چیست؟', 'مربی رشد، فقط ۲ دقیقه وقت دارم', 'مربی رشد، حافظه فروشگاه چه می‌گوید؟', 'مربی رشد، تمرین مدیریت امروز چیست؟', 'مربی رشد، ریشه افت فروش چیست؟', 'مربی رشد، اثر واقعی اقدام چه بود؟', 'برنامه رشد من چیست؟', 'مربی رشد، چرا این پیشنهاد؟', 'از جلسه رشد قبلی چه آموختم؟', 'مربی رشد، قرار بعدی من چیست؟', 'نتیجه برنامه رشد چیست؟', 'مربی رشد، کدام روش را تکرار کنم؟', ...QUICK] : QUICK).map((q) => <button key={q} type="button" className="btn" disabled={busy} onClick={() => ask(q, { mode: 'text' })}>{q}</button>)}
        </div>
        <ol className="assistant-turns" aria-live="polite">
          {turns.map((t, i) => (
            <li key={i} className={t.role}>
              {t.text}
              {t.actions && t.actions.length > 0 && (
                <span className="assistant-actions">
                  {t.actions.map((a) => (a.href.startsWith('tel:')
                    ? <a key={a.href} className="btn" href={a.href} dir="auto">{a.label}</a>
                    : <a key={a.href} className="btn" href={a.href}>{a.label}</a>))}
                </span>
              )}
            </li>
          ))}
          {busy && <li className="assistant muted">…</li>}
        </ol>
        {error && <p className="notice" role="alert" style={{ margin: 0 }}>{error}</p>}
        <form className="inline-form" onSubmit={(e) => { e.preventDefault(); void ask(text, { mode: 'text' }); }}>
          <label className="sr-only" htmlFor="assistant-q">سؤال</label>
          <input id="assistant-q" value={text} onChange={(e) => setText(e.target.value)} maxLength={500} placeholder="سؤالت را بنویس…" style={{ flex: 1, minInlineSize: 0 }} />
          <button type="submit" className="btn btn-primary" disabled={busy || !text.trim()}>بپرس</button>
          {Ctor && <button type="button" className="btn" onClick={listen} aria-pressed={listening} disabled={busy}>{listening ? 'گوش می‌دهم… (توقف)' : '🎤 بگو'}</button>}
        </form>
        <label className="muted" style={{ display: 'flex', gap: 6, alignItems: 'center' }}>
          <input type="checkbox" checked={speak} onChange={(e) => setSpeak(e.target.checked)} /> جواب را بلند بخوان
        </label>
        <p className="muted" style={{ margin: 0 }}>کیمیاگر فقط می‌خواند و پیشنهاد می‌دهد؛ چیزی نمی‌فرستد و چیزی را تغییر نمی‌دهد. صدا در مرورگر خودتان به متن تبدیل می‌شود و فقط متن فرستاده می‌شود.</p>
      </div>
    </section>
  );
}
