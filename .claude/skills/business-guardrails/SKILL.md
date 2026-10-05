---
name: business-guardrails
description: نگاشت قواعد غیرقابل مذاکره GR-01 تا GR-08 به نقاط اجرا در کد، فرمول تصمیم تخفیف، گردش تأیید انسانی و تشخیص فوریت کاذب. مرجع الزامی هر کدی که تخفیف، قیمت، کمپین، پیام یا پیشنهاد تولید میکند.
---

# هدف
جلوگیری از آسیب به فروشنده و مشتری: تخفیف زیانده، کاهش خودکار قیمت، فوریت کاذب، پیام پرخطر بدون تأیید. این سند هر قاعده را به «کجا در کد اجرا شود» و «کدام تست الزامی است» وصل میکند.

# زمان استفاده
هر کدی که خروجی آن یکی از اینهاست: تخفیف، قیمت، کمپین، پیام، پیشنهاد (suggestion)، سگمنت پولی.

# جدول قواعد
| کد | قاعده | جای اجرا در کد | تست الزامی |
|---|---|---|---|
| GR-01 | جداسازی تننت با seller_id + RLS | سیاستهای Postgres، الگوی tenant-isolation | تست منفی cross-tenant با psql |
| GR-02 | ممنوعیت فوریت کاذب | Validator قالب پیام در ماژول پیامرسانی | تست الگوهای ممنوع فارسی |
| GR-03 | تخفیف فقط اگر سود خالص افزایشی > 0 | `DiscountPort.evaluateDiscount` در domain | تست دلتای سود منفی → reject |
| GR-04 | ممنوعیت کاهش خودکار قیمت بدون تأیید | مسیر اجرای suggestion با گیت approval | تست: اجرا بدون ticket → خطا |
| GR-05 | تأیید انسانی + Audit Log برای پیام پرخطر | `ApprovalService` + `action_outcome_logs` | تست: پیام پرخطر بدون تأیید ارسال نمیشود |
| GR-06 | حذف خرید لغو/بازپرداخت/تقلبی از تحلیلات | WHERE مشترک در لایه BI | Golden test روی دیتای آلوده |
| GR-07 | Jobهای idempotent و retryable | Worker + کلید idempotency | اجرای دوباره Job → اثر صفر |
| GR-08 | رمزنگاری، حداقل دسترسی، RBAC، Audit Log | Policies + Audit trigger + Vault | تست دسترسی نقش ناکافی |

# فرمول تصمیم تخفیف
$$\Delta NetProfit = (NewMargin - CurrentMargin) - ChannelCost - ReturnCost > 0$$

- **NewMargin**: حاشیه سود پس از تخفیف (قیمت جدید − هزینه متغیر) × تعداد مورد انتظار
- **CurrentMargin**: حاشیه سود فعلی × تعداد فعلی
- **ChannelCost**: هزینه ارسال پیام/کانال برای فعالسازی این تخفیف
- **ReturnCost**: هزینه مورد انتظار بازگشت کالا و رشد تقلب ناشی از تخفیف

فقط اگر نامساوی برقرار باشد پیشنهاد تخفیف مجاز است؛ وگرنه reject با دلیل `non_incremental_profit`.

# آستانههای عددی قابل پیکربندی
```json
{
  "max_discount_percent": 30,
  "high_risk_threshold": 70,
  "daily_message_cap": 3,
  "quiet_hours_start": "22:00",
  "quiet_hours_end": "08:00",
  "min_lift": 1.2
}
```

# گردش تأیید انسانی
```
draft ──submit──▶ pending_approval ──approve──▶ approved ──run──▶ executed ──track──▶ measured
                        │
                        └──reject──▶ rejected (با دلیل، ثبت در Audit Log)
```
| وضعیت | مجاز بعدی | شرط گذار |
|---|---|---|
| draft | pending_approval | فرم کامل + فرمول GR-03 محاسبهشده |
| pending_approval | approved / rejected | فقط انسان دارای نقش مالک/ادمین |
| approved | executed | در پنجره زمانی مجاز (Quiet Hours نه) |
| executed | measured | ثبت Outcome در action_outcome_logs |
| measured | — | خوراک حلقه یادگیری |

# تشخیص فوریت کاذب
الگوهای ممنوع در متن پیام (GR-02):
- «فقط تا امروز»، «آخرین فرصت»، «دیگر برگشت نیست» **بدون رویداد تقویمی واقعی** در events_calendar
- شمارش معکوس ساختگی (تایمر که به مهل واقعی وصل نیست)
- «X نفر در حال خریدند» با عدد تصادفی
- «قیمت فردا بالا میرود» بدون تغییر قیمت برنامهریزیشده واقعی

تریگرهای مجاز (واقعی و قابل اثبات):
- اتمای موجودی واقعی ثبتشده در سیستم
- پایان پروموشن ثبتشده در events_calendar
- تاریخ انقضای واقعی کوپن در دیتابیس

# تست پذیرش (حداقل ۶ تست منفی)
1. تخفیف با ΔNetProfit = −۵۰۰۰ → سیستم باید reject کند.
2. تخفیف سودده اما بدون ticket تأیید → اجرا باید block شود (GR-04).
3. پیام با سکور ریسک > 70 بدون تأیید انسانی → صف ارسال نباید آن را بردارد.
4. پیام حاوی «فقط تا امروز» بدون رویداد واقعی → validator باید رد کند.
5. ارسال پیام سوم در روز به یک مشتری با daily_message_cap=3 → باید در صف فردا برود.
6. حذف فیلد seller_id از ورودی evaluateDiscount → خطای صریح، نه پیشفرض.
7. اجرای دوباره Job ارسال کمپین → هیچ پیام تکراری ارسال نشود (GR-07).

# ارجاعات
- [tenant-isolation](../tenant-isolation/SKILL.md) — GR-01
- [campaign-orchestration](../campaign-orchestration/SKILL.md) — اجرای کمپین و Action Outcome Log
- [market-basket-recommender](../market-basket-recommender/SKILL.md) — قفل انسانی پیشنهادها
