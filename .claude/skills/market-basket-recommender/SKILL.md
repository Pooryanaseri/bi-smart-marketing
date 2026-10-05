---
name: market-basket-recommender
description: کشف قوانین همخریدی با الگوریتم Apriori/FP-Growth و رتبهبندی سودمحور قوانین؛ خروجی به جدول suggestions با قفل تأیید انسانی برای هر پیشنهاد تخفیفی.
---

# هدف
کشف اینکه کدام محصولات واقعاً با هم خرید میشوند و تولید Bundle/Cross-sell/Upsell فقط بر اساس قوانین با Lift معنادار و سود خالص افزایشی.

# زمان استفاده
- تولید پیشنهادها در فاز ۲ (decide & act)
- طراحی Bundle و کمپین Cross-sell برای فروشنده

# آمادهسازی سبد
- **سبد = `order_id`** (هر فاکتور یک سبد)
- خطوط تکراری همان محصول در یک سفارش ادغام میشوند (sum تعداد)
- آیتمهای refunded/canceled حذف میشوند (GR-06)
- حداقل: سبد با یک آیتم حذف نمیشود ولی در قوانین شرکت نمیکند

```python
baskets = (lines[~lines["refunded"]]
           .groupby("order_id")["sku"]
           .agg(lambda s: sorted(set(s))))
```

# الگوریتم
Apriori یا FP-Growth با پارامترهای config:
- `min_support` (پیشفرض 0.01) — حداقل سهم سبد حاوی آیتمست
- `min_confidence` (پیشفرض 0.2)
- قانون معتبر فقط اگر **Lift > 1** (و ترجیحاً > min_lift از config)

```python
def mine_rules(baskets, min_support, min_confidence, min_lift):
    rules = []
    itemsets = fpgrowth(baskets, min_support=min_support)
    for A, B in pairs_within(itemsets):
        support = support_of(A | B, baskets)
        conf    = support_of(A | B) / support_of(A)
        lift    = conf / support_of(B)
        if conf >= min_confidence and lift > min_lift:
            rules.append((A, B, support, conf, lift))
    return rules
```

# رتبهبندی سودمحور
$$score = Lift \times Margin \times ExpectedUplift$$

- **Margin**: حاشیه سود محصول پیشنهادی (B)
- **ExpectedUplift**: نسبت افزایش مورد انتظار فروش تخمینی
- هر پیشنهاد دارای تخفیف باید از فرمول GR-03 عبور کند؛ در غیر این صورت کنار گذاشته میشود.

# Bundle و Cross-sell و Upsell
- **Bundle**: دو آیتم در یک قانون دوسویه با lift بالا و مکمل → پکیج
- **Cross-sell**: قانون A→B با conf و lift قابل قبول، پیش از پرداخت
- **Upsell**: همان محصول در نسخه گرانتر با الگوی خرید سگمنت Champion

# خروجی Suggestions
مطابق جدول `suggestions (id, seller_id, customer_id, type, payload, score, status, created_at)`:

```json
{
  "id": "uuid",
  "seller_id": "uuid",
  "customer_id": "uuid",
  "type": "cross_sell",
  "payload": {
    "base_sku": "SKU-1001",
    "recommended_sku": "SKU-2004",
    "support": 0.034,
    "confidence": 0.41,
    "lift": 2.7,
    "expected_uplift": 0.15,
    "margin": 0.32,
    "discount_percent": 0
  },
  "score": 0.13,
  "status": "pending_approval",
  "created_at": "2025-01-15T09:30:00Z"
}
```

# قفل انسانی
هر پیشنهادی که شامل تخفیف یا تغییر قیمت است (GR-04) یا پیام پرخطر دارد (GR-05) با `status=pending_approval` ذخیره میشود و بدون تأیید انسانی هرگز اجرا نمیشود؛ گذار وضعیت در Audit Log ثبت میگردد.

# تست پذیرش
سبد نمونه: `{A,B}` ×۴۰ سبد، `{A}` ×۵۰، `{B}` ×۴۵، `{A,C}` ×۱۰ از ۱۰۰ سبد.
انتظار: قانون `A→B` با lift = 0.8/0.45 ≈ 1.78 > 1 کشف شود و قانون `A→C` با lift < 1 حذف شود.
همچنین پیشنهاد تخفیفی با ΔNetProfit منفی باید رد شود.

# آنتیپترنها
- قوانین با support بسیار پایین (نویز، پیشنهاد بیربط)
- Over-generalization: قوانین روی همه فروشندگان مشترک بهجای per-seller
- رتبهبندی صرفاً با confidence (بدون Lift) که آیتمهای پرفروش را بیشازحد بالا میبرد
- اجرای خودکار پیشنهاد تخفیف بدون قفل انسانی

# ارجاعات
- [business-guardrails](../business-guardrails/SKILL.md) — GR-03/04/05
- [rfm-segmentation](../rfm-segmentation/SKILL.md) — سگمنتهای ورودی
