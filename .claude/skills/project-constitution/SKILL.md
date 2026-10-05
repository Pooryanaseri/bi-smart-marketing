---
name: project-constitution
description: مرجع همیشه-اول معماری، نامگذاری، مرزهای ماژول و Definition of Done برای پلتفرم BI و مارکتینگ هوشمند چندکاربره. هر پاسخ Claude پیش از هر کدنویسی باید با این سند همسو باشد.
---

# هدف
این سند «قانون اساسی» پروژه است و لایههای معماری، قواعد نامگذاری، مرزهای ماژول و تعریف «انجامشده» را ثابت میکند تا هر تولید کد، بازبینی یا ریفاکتور با یک استاندارد واحد انجام شود. هیچ فایل، ماژول یا مهاجرتی نباید بدون رعایت این سند merge شود.

# زمان استفاده
- پیش از ساخت هر ماژول، سرویس، جدول یا Migration جدید
- هنگام Code Review و تصمیم درباره پذیرش PR
- وقتی دو راهحل ممکن وجود دارد و باید معیار انتخاب روشن باشد
- هنگام onboarding اعضای جدید تیم یا تولید کد توسط ایجنت

# لایهبندی و مرزها
جریان وابستگی فقط در یک جهت است:

```
domain ← application ← infrastructure ← interface
```

- **domain**: موجودیتها، قواعد کسبوکار خالص (مثل GR-03)، بدون هیچ وابستگی به فریمورک.
- **application**: موارد کاربرد (Use Cases)، ارکستراسیون، تراکنشها.
- **infrastructure**: پیادهسازی دیتابیس (Supabase/Postgres)، صفها، سرویسهای خارجی.
- **interface**: API، Webhook، UI.

قاعده طلایی: ماژولها فقط از طریق `index.ts` (نقطه ورود عمومی) و فقط با قرارداد **Port** با هم حرف میزنند؛ نه مستقیم به پیادهسازی یکدیگر.

# نامگذاری
| نوع | الگو | نمونه |
|---|---|---|
| جدول | snake_case جمع | `order_items`, `referral_logs` |
| ستون | snake_case | `seller_id`, `created_at` |
| تابع | verb_noun | `calc_discount_delta`, `resolve_segment` |
| فایل | kebab-case برای ماژولها، PascalCase برای کامپوننتها | `discount-policy.ts`, `KpiCard.tsx` |
| کامیت | Conventional Commits | `feat(rfm): add NTILE scoring`, `fix(rls): add seller_members policy` |

# قرارداد ماژول
هر ماژول یک Port عمومی دارد؛ مصرفکننده فقط این قرارداد را میبیند:

```typescript
// modules/pricing/index.ts
export interface DiscountPort {
  /**
   * GR-03 و GR-04: هیچ تخفیفی بدون سود خالص افزایشی
   * و بدون تأیید انسانی اجرا نمیشود.
   */
  evaluateDiscount(input: {
    sellerId: string;
    productId: string;
    candidatePercent: number;
  }): Promise<Decision>;

  submitForApproval(decision: Decision): Promise<ApprovalTicket>;
}

export type Decision =
  | { kind: "allow"; netProfitDelta: number }
  | { kind: "reject"; reason: "non_incremental_profit" | "missing_approval" };
```

# Definition of Done
- [ ] RLS فعال و سیاستهای seller_id برای جدول(های) جدید نوشته و تست شده است (GR-01)
- [ ] کوئریها خریدهای لغوشده/بازپرداختشده/تقلبی را حذف میکنند (GR-06)
- [ ] هیچ تخفیف/قیمت/پیام پرخطری بدون مسیر تأیید انسانی منتشر نمیشود (GR-03/04/05)
- [ ] Jobهای پسزمینه idempotent و retryable هستند (GR-07)
- [ ] رمزنگاری، RBAC و Audit Log برای عملیات حساس برقرار است (GR-08)
- [ ] تستهای منفی (cross-tenant، پیام ممنوع، تخفیف زیانده) سبز هستند
- [ ] نامگذاری و لایهبندی مطابق این سند است
- [ ] مهاجرت دوبار اجرا شده و نتیجه یکسان است

# آنتیپترنهای ممنوع
- فراخوانی دیتابیس از داخل `interface` یا import کردن `infrastructure` از `domain`
- دور زدن `index.ts` و import عمقی از مسیر داخلی ماژول دیگر
- منطق قواعد کسبوکار (سود، تخفیف، سگمنت) داخل کامپوننت UI یا کوئری ad-hoc
- «God module» که هم SQL مینویسد، هم ارسال پیام، هم تصمیم قیمت
- Hard-code کردن آستانهها (باید از config خوانده شود)

# تست پذیرش
- مرز لایهها: هیچ فایلی در `domain` وابستگی به `infrastructure` ندارد (چک با lint/import rule).
- هر ماژول فقط `index.ts` عمومی دارد و سایر مصرفکنندگان از آن import میکنند.
- یک PR نمونه با نامگذاری غلط باید توسط checklist رد شود.

# ارجاعات
- [tenant-isolation](../tenant-isolation/SKILL.md) — الگوی اجباری seller_id و RLS
- [business-guardrails](../business-guardrails/SKILL.md) — GR-01 تا GR-08 و فرمول تخفیف
