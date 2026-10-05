---
name: campaign-orchestration
description: ارکستراسیون کمپین با ماشین وضعیت، ریسکامداری پیام، Frequency Cap، سکوت شبانه و اولویت کانال؛ هر پیام پرخطر فقط با تأیید انسانی و ثبت در action_outcome_logs اجرا میشود.
---

# هدف
اجرای قابل کنترل و قابل سنجش کمپینها: مخاطب درست، کانال بهینه، زمان مجاز، بدون فوریت کاذب و با حلقه یادگیری از Outcome واقعی.

# زمان استفاده
- اجرای کمپین winback یا معرفی محصول در فاز ۲
- ارسال هر پیام انبوه یا شخصیسازیشده به مشتریان فروشنده

# ماشین وضعیت کمپین
```
draft ──schedule──▶ scheduled ──start──▶ running ──pause──▶ paused ──resume──▶ running
 running ──finish──▶ completed ──collect──▶ measured
```
| وضعیت | گذارهای مجاز | شرط |
|---|---|---|
| draft | scheduled | مخاطب + قالب + کانال + پنجره زمانی مشخص |
| scheduled | running / paused(موقت) | رسیدن زمان شروع در Quiet Hours مجاز |
| running | paused / completed | Frequency Cap و ریسک پیام برقرار |
| paused | running / completed | منابع یا تأیید برقرار |
| completed | measured | جمع آوری Outcome کامل |
| measured | — | خوراک حلقه یادگیری |

# عملکرد ریسک
score پیام = مجموع وزنی:
- درصد تخفیف (وزن ۳۵٪)
- حجم گیرندگان (وزن ۳۵٪)
- حساسیت مشتری (وزن ۳۰٪)

اگر score ≥ `high_risk_threshold` (پیشفرض ۷۰) → گذار به `pending_approval` اجباری (GR-05) و ثبت در Audit Log. بدون تأیید انسانی، پیام از صف ارسال خارج نمیشود.

# Frequency Cap و Quiet Hours
- حداکثر `daily_message_cap` پیام در روز به هر مشتری (پیشفرض ۳)
- بین `quiet_hours_start` (۲۲:۰۰) و `quiet_hours_end` (۰۸:۰۰) هیچ پیام ارسال نمیشود؛ صف به پنجره بعدی موکول میکند

# اولویت کانال
ترتیب: **Push → SMS → Email**. دلیل: هزینه ارسال Push تقریباً صفر و نرخ افت تحویل کم است؛ SMS گرانترین است و فقط برای پیامهای بحرانی یا مخاطبان بدون Push فعال؛ Email ارزان ولی با نرخ بازشدن پایینتر، برای محتوای بلند. کانال بعدی فقط وقتی انتخاب میشود که کانال قبلی در بازه معقول تحویل نشده باشد.

# ممنوعیت فوریت کاذب در قالب پیام
❌ بد:
> «فقط تا امشب ساعت ۱۲! آخرین فرصت! بعد از این دیگر تخفیف نمیآید!»

✅ خوب:
> «سلام! کفش ورزشی مدل X که دیدید، تا پایان پروموشون ثبتشده در تقویم (پنجشنبه ۲۶ دی) ۱۵٪ ارزانتر است.»

قاعده: هر ددلاین باید به یک رویداد واقعی در `events_calendar` یا انقضای واقعی کوپن وصل باشد (GR-02).

# Action Outcome Log
```sql
CREATE TABLE IF NOT EXISTS public.action_outcome_logs (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id     uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
  campaign_id   uuid,
  suggestion_id uuid,
  channel       text NOT NULL,
  customer_id   uuid NOT NULL,
  status        text NOT NULL,           -- sent / delivered / opened / converted / failed
  outcome       jsonb NOT NULL DEFAULT '{}'::jsonb,
  risk_score    numeric(5,2),
  approved_by   uuid,                    -- تأییدکننده انسانی (GR-05)
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS aol_seller_created_idx
  ON public.action_outcome_logs (seller_id, created_at DESC);
ALTER TABLE public.action_outcome_logs ENABLE ROW LEVEL SECURITY;
```

# حلقه یادگیری
1. Outcome هر پیام در `action_outcome_logs` ثبت میشود.
2. نرخ تبدیل هر (سگمنت × کانال × قالب) محاسبه میشود.
3. وزنهای ریسک و کانالهای موفق به موتور پیشنهاد بازمیگردند (min_lift از config بهروزرسانی میشود).

# تست پذیرش
1. کمپین با ریسک ۸۵ بدون تأیید → ارسال block میشود.
2. پیام چهارم در روز → صف به فردا موکول میشود.
3. ارسال در ۲۳:۰۰ → در صف Quiet Hours میماند.
4. قالب با «فقط تا امروز» بدون رویداد → validator رد میکند.
5. اجرای دوباره Worker کمپین → هیچ پیام تکراری (GR-07).

# ارجاعات
- [business-guardrails](../business-guardrails/SKILL.md) — GR-02/04/05/07
- [persian-rtl-design-system](../persian-rtl-design-system/SKILL.md) — قالب پیام RTL
