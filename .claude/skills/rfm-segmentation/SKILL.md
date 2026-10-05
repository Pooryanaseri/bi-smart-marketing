---
name: rfm-segmentation
description: پیادهسازی سگمنتاسیون RFM روی فاکتورهای واقعی فروشنده با فیلتر اجباری GR-06، نرمالسازی NTILE و خروجی JSON پایدار برای موتور پیشنهاد و کمپین.
---

# هدف
بازدید، تکرار خرید و ارزش پولی هر مشتری را محاسبه و به سگمنتهای قابل اقدام (Champion تا Churned) تبدیل کند تا کمپینها بر اساس رفتار واقعی و نه حدس تصمیم بگیرند.

# زمان استفاده
- ساخت داشبورد سگمنت فروشنده (فاز ۱ BI)
- ورودی موتور پیشنهاد و انتخاب مخاطب کمپین (فاز ۲)

# ورودیها
منابع: `invoices` (سرِ فاکتور) و `order_items`. فیلتر اجباری GR-06 — حذف لغو، بازپرداخت و تقلب:

```sql
WHERE i.status NOT IN ('canceled', 'refunded')
  AND i.is_fraudulent = false
  AND i.seller_id = $1
```

# پنجره زمانی و نرمالسازی
پنجره پیشفرض: ۳۶۵ روز گذشته. R = روز از آخرین خرید، F = تعداد فاکتور، M = مبلغ کل.

```sql
WITH base AS (
  SELECT i.customer_id,
         (CURRENT_DATE - MAX(i.paid_at)::date)          AS recency_days,
         COUNT(DISTINCT i.id)                            AS frequency,
         SUM(oi.quantity * oi.unit_price)                AS monetary
  FROM invoices i
  JOIN order_items oi ON oi.invoice_id = i.id
  WHERE i.seller_id = $1
    AND i.status NOT IN ('canceled', 'refunded')
    AND i.is_fraudulent = false
    AND i.paid_at >= CURRENT_DATE - INTERVAL '365 days'
  GROUP BY i.customer_id
)
SELECT customer_id, recency_days, frequency, monetary,
       NTILE(5) OVER (ORDER BY recency_days ASC)  AS r_score, -- کمتر = بهتر = امتیاز بالاتر
       NTILE(5) OVER (ORDER BY frequency DESC)    AS f_score,
       NTILE(5) OVER (ORDER BY monetary DESC)     AS m_score
FROM base;
```

نکته: برای R مقایسه صعودی است چون recency کمتر بهتر است؛ در صورت نیاز جهت را با `6 - NTILE` معکوس کنید تا ۵ همیشه بهترین باشد.

# جدول سگمنتها
| سگمنت | شرط R/F/M |
|---|---|
| Champion / VIP | R ≥ 4 و F ≥ 4 و M ≥ 4 |
| Loyal | R ≥ 3 و F ≥ 3 و M ≤ 5 |
| New | R ≥ 4 و F ≤ 2 |
| At Risk | R ≤ 2 و F ≥ 3 |
| Hibernating | R ≤ 2 و F ≤ 2 |
| Churned | recency_days > 180 و F = 1 |

اولویت برچسبگذاری از بالا به پایین است (اولین تطبیق برنده است).

# خروجی JSON
```json
{
  "seller_id": "uuid",
  "customer_id": "uuid",
  "recency_days": 12,
  "frequency": 7,
  "monetary": 2450000,
  "r_score": 5,
  "f_score": 4,
  "m_score": 4,
  "segment": "Champion",
  "computed_at": "2025-01-15T09:30:00Z"
}
```

# قواعد الزامی
- فیلتر GR-06 در هر اجرا و بدون استثنا
- `seller_id` صریح در کوئری؛ اتکا به RLS بهتنهایی برای Job کافی نیست
- خروجی deterministic: دو اجرای همزمان روی یک snapshot باید نتیجه یکسان بدهد
- آستانه سگمنت در config، نه hard-code

# Golden Test
داده ثابت (سه مشتری، ۳۶۵ روز، بدون لغو):
1. مشتری با recency=5، frequency=9، monetary=بالاترین → انتظار `Champion`
2. مشتری با recency=200، frequency=4 → انتظار `At Risk`
3. مشتری با recency=250، frequency=1 → انتظار `Churned`

هر تست باید segment و سه score را دقیقاً مطابق انتظار برگرداند؛ تغییر فیلتر GR-06 نباید نتیجه را عوض کند (چون ورودی تمیز است) ولی افزودن یک فاکتور refunded نباید M یا F را تغییر دهد.

# آنتیپترنها
- محاسبه روی کل مشتریان بدون seller_id (نشت بینTenant و عدم مقیاسپذیری)
- احتساب سفارش لغوشده در M (تورم ارزش مشتری)
- تغییر آستانهها بدون Golden Test
- نگهداری سگمنت در حافظه اپ بهجای ذخیره با `computed_at`

# ارجاعات
- [business-guardrails](../business-guardrails/SKILL.md) — GR-06
- [tenant-isolation](../tenant-isolation/SKILL.md) — GR-01
- [market-basket-recommender](../market-basket-recommender/SKILL.md) — مصرف خروجی
