import {context as reviewContext,installed as reviewsInstalled} from "@/modules/support/reviews";
import {recommend} from "@/modules/support/audience";
import {findings} from "@/modules/support/findings";
import { draftLink, scenario } from '@/lib/growth-dialog';
import { readJournal,growthContext } from '@/modules/coaching';
import { growthIntent, coachResponse } from '@/lib/growth-guidance';
import { businessToday } from '@/lib/as-of';
import { ApiError, apiQuery } from '@/lib/api';
import { analyticsAsOf } from '@/lib/as-of';
import { cleanMessage } from '@/lib/assistant.mjs';
import { answer, type ChatTurn } from '@/modules/assistant';

export const runtime = 'nodejs';   // the database driver (pg over TCP) is not available on the edge runtime

/**
 * POST /api/v1/assistant/chat — «کیمیاگر»: a question ("چی بفروشم؟"، "به کی زنگ بزنم؟") in, a short Persian answer
 * out, from what the app already computed. Read-only; nothing is written or sent.
 *
 * Body: { message: string (≤ 500), history?: [{ role: 'user'|'assistant', text }] (last 6 used),
 *         input?: { mode: 'text'|'voice', transcript_confidence?: 0..1, lang?: 'fa-IR' },
 *         audio?: { mime, base64 } }  — the browser transcribes with the Web Speech API and sends the text; a raw
 *         audio payload is recognised but refused until a transcription provider is configured.
 * Answer: { reply, speak: { text, lang }, mode: 'llm'|'rules', tools, actions: [{ label, href }] (where to act on it: tel:
 *         links to the call list's customers, the pages of today's tasks…, built on the server), fallback_reason?, input_mode }.
 * Limits: 10 questions a minute per user (ASSISTANT_RATE_PER_MIN).
 */
export const POST = apiQuery(async ({ body, run, claims }) => {
  if (body.audio !== undefined) {
    throw new ApiError(422, 'transcription_not_configured', 'صدای خام پذیرفته نمی‌شود؛ متن گفته‌شده را بفرستید (تشخیص گفتار مرورگر).');
  }
  const message = cleanMessage(body.message);
  if (!message) throw new ApiError(422, 'invalid_request', 'پیام لازم است (حداکثر ۵۰۰ نویسه).');
  if (claims.seller_role==='staff') {
    const reply='برای ثبت فروش، درخواست بدون خرید یا جست‌وجوی مشتری از منوی فروشگاه استفاده کنید. گزارش‌های مدیریتی برای این حساب در دسترس نیست.';
    return {reply,speak:{text:reply,lang:'fa-IR'},mode:'rules',tools:[],actions:[],fallback_reason:'staff_access'};
  }
  const input = (body.input ?? {}) as { mode?: unknown; transcript_confidence?: unknown };
  const mode = input.mode === 'voice' ? 'voice' : 'text';
  const confidence = typeof input.transcript_confidence === 'number' ? input.transcript_confidence : null;
  const history: ChatTurn[] = Array.isArray(body.history)
    ? (body.history as { role?: unknown; text?: unknown }[]).slice(-6).flatMap((t) => {
        const text = cleanMessage(t?.text, 2000);
        return (t?.role === 'user' || t?.role === 'assistant') && text ? [{ role: t.role as ChatTurn['role'], text }] : [];
      })
    : [];
  // a voice transcript the browser itself doubts: ask again rather than act on a misheard question
  if (mode === 'voice' && confidence !== null && confidence < 0.5) {
    const reply = 'خوب نشنیدم؛ یک بار دیگه بگو.';
    return { reply, speak: { text: reply, lang: 'fa-IR' }, mode: 'rules', tools: [], actions: [], fallback_reason: 'low_transcript_confidence', input_mode: mode };
  }
  if (claims.seller_role==='owner' && /پیشنهاد برای گروه|پیشنهاد گروهی|بررسی پیشنهادها|تأیید مربی|جذب مشتری جدید/.test(message)) {
    const ctx=await run(async db=>await reviewsInstalled(db)?await reviewContext(db):null);
    if(ctx){
      const group=/معوق|برگشتی/.test(message)?'late':/ارزشمند/.test(message)?'VIP':/غیرفعال/.test(message)?'Churned':/متقاضی/.test(message)?'inquiry':'prospect';
      const goal=group==='late'?'collect':group==='prospect'?'reach':group==='inquiry'?'convert':'retain';
      const idea=recommend(ctx.profile,group,goal);
      const reply='پیش‌نویس برای بررسی '+(ctx.authority==='support'?'مربی':'مالک')+' · '+idea.action+' معیار · '+idea.metric;
      return {reply,speak:{text:reply,lang:'fa-IR'},mode:'rules',tools:['growth'],actions:[{label:'بررسی گروه و شرایط اجرا',href:'/decisions?group='+group+'&goal='+goal}],input_mode:mode};
    }
  }
  if (claims.seller_role === 'owner' && /عارضه|تحلیل مربی|نظر مربی|مسئله اصلی|اولویت بررسی|مشکل کسب|شناخت کسب/.test(message)) {
    const coachOnly = /تحلیل مربی|نظر مربی/.test(message);
    const top = await run(async db => (await findings(db,businessToday(),coachOnly))?.top);
    const reply = top ? 'اولویت بررسی در پرونده · '+top.first.body.title+'\n'+top.next
      : coachOnly ? 'مربی هنوز مسئله بازی با شما به اشتراک نگذاشته است.' : 'مسئله بازی برای بررسی ثبت نشده است. می‌توانید دغدغه خود را بنویسید یا منتظر گزارش مشترک مربی بمانید.';
    return {reply,speak:{text:reply,lang:'fa-IR'},mode:'rules',tools:['growth'],actions:[{label:'عارضه‌یابی و بهبود کسب‌وکار',href:'/growth/diagnosis'}],input_mode:mode};
  }
  if (claims.seller_role === 'owner' && growthIntent(message, history)) {
    const today=businessToday();
    const {reply,href} = await run(async db => {
      const journal = await readJournal(db);
      if (!journal) return {reply:'برای فعال شدن مربی، پایگاه داده باید به‌روز شود.',href:'/growth'};
      const context=await growthContext(db,journal);
      const reply=coachResponse(message,journal,context,today,history);
      const href=context.day?.pace.date===today && reply.includes('بررسی '+today+' · ') ? draftLink(scenario(message,history,today).value,today,journal.revision) : '/growth';
      return {reply,href};
    });
    return { reply, speak: { text: reply, lang: 'fa-IR' }, mode: 'rules', tools: ['growth'],
      actions: href!=='/growth' ? [{label:'تنظیم محدودیت امروز',href}] : [{ label: 'مسیر رشد من', href: '/growth' }], input_mode: mode };
  }
  const started = Date.now();
  try {
    const result = await answer(run, message, history, analyticsAsOf());
    console.info('[assistant]', {mode: result.mode, tools: result.tools, fallback: result.fallback_reason, elapsed_ms: Date.now() - started});
    return { ...result, input_mode: mode };
  } catch (error) {
    console.warn('[assistant]', {status: 'failed', elapsed_ms: Date.now() - started});
    throw error;
  }
}, { perMin: Number(process.env.ASSISTANT_RATE_PER_MIN ?? 10) });
