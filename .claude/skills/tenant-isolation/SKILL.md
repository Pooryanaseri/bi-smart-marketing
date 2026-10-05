---
name: tenant-isolation
description: الگوی اجباری جداسازی چندکاربره با seller_id و Row Level Security در Supabase/Postgres. هر جدول، کوئری، Job و تستی که به داده فروشندگان دست میزند باید از این سند پیروی کند.
---

# هدف
تضمین اینکه هیچ کاربری (یا Job یا باگ) هرگز به ردیفهای فروشنده دیگر دسترسی خواندن/نوشتن ندارد. جداسازی باید در **لایه دیتابیس** تضمین شود، نه در کد اپلیکیشن یا UI.

# زمان استفاده
- ساخت هر جدول جدید در اسکیمای کسبوکار
- نوشتن هر کوئری، View، Function یا Job پسزمینه
- بازبینی امنیتی (security-auditor) یا اشکالزدایی دسترسی داده

# الگوی اجباری جدول
هر جدول tenant-scoped **باید** این ستونها را داشته باشد:

```sql
CREATE TABLE IF NOT EXISTS public.invoices (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES sellers(id) ON DELETE CASCADE,
  -- ... ستونهای کسبوکار ...
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS invoices_seller_created_idx
  ON public.invoices (seller_id, created_at DESC);
```

# الگوی RLS
نقشه عضویت کاربر→فروشنده از جدول `seller_members` خوانده میشود و سیاستها مستقیم به `auth.uid()` وصلند:

```sql
ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invoices FORCE ROW LEVEL SECURITY; -- حتی برای مالک جدول

CREATE POLICY invoices_select_own ON public.invoices
  FOR SELECT TO authenticated
  USING (
    seller_id IN (
      SELECT sm.seller_id
      FROM public.seller_members sm
      WHERE sm.user_id = auth.uid()
    )
  );

CREATE POLICY invoices_all_own ON public.invoices
  FOR ALL TO authenticated
  USING (
    seller_id IN (
      SELECT sm.seller_id
      FROM public.seller_members sm
      WHERE sm.user_id = auth.uid()
    )
  )
  WITH CHECK (
    seller_id IN (
      SELECT sm.seller_id
      FROM public.seller_members sm
      WHERE sm.user_id = auth.uid()
    )
  );
```

# چکلیست کوئری
- [ ] آیا جدول seller_id دارد و RLS + FORCE فعال است؟
- [ ] آیا سیاست SELECT و WITH CHECK هر دو نوشته شده؟
- [ ] آیا ایندکس `(seller_id, created_at DESC)` وجود دارد؟
- [ ] آیا Viewها با `security_invoker = true` ساخته شدهاند؟
- [ ] آیا Function با `SECURITY DEFINER` دارای `SET search_path = public` و فیلتر seller_id داخلی است؟

# Jobها و Workerها
Workerها RLS را ندارند؛ باید صراحتاً کانتکست فروشنده را ست کنند (idempotent و retryable — GR-07):

```sql
BEGIN;
  SELECT set_config('app.seller_id', $1, true); -- local به تراکنش
  -- کوئریهای مربوط به همان seller
COMMIT;
```

در کد، هر پیام صف دقیقاً یک `seller_id` حمل میکند و هر retry همان کانتکست را بازسازی میکند.

# تستهای منفی
1. **خواندن بینهاید](»): کاربر A با token معتبر `GET /invoices` صدا میزند؛ نباید ردیفی از فروشنده B ببیند.
2. **تست مستقیم psql** (اثبات واقعی عدم دسترسی):
   ```sql
   SET ROLE authenticated;
   SELECT set_config('request.jwt.claims',
     json_build_object('sub','11111111-1111-1111-1111-111111111111')::text, true);
   SELECT count(*) FROM public.invoices
     WHERE seller_id = '22222222-2222-2222-2222-222222222222'; -- فروشنده B
   -- نتیجه الزامی: 0
   ```
3. **نوشتن جعلی**: INSERT با `seller_id` فروشنده دیگر باید با خطای RLS (WITH CHECK) شکست بخورد.
4. **UPDATE بینTenant**: کاربر A سعی میکند ردیف فروشنده B را آپدیت کند → 0 ردیف متأثر.
5. **Job بدون کانتکست**: اجرای Worker بدون `app.seller_id` نباید هیچ ردیفی را touch کند.
6. **View**: کوئری از View بدون security_invoker نباید ردیفهای دیگر فروشنده را برگرداند.

# آنتیپترنها
- استفاده از `service_role` key در کلاینت (مرورگر/موبایل) — فقط در سرورِ مورد اعتماد
- ساخت View بدون `security_invoker = true` که tenant_id را لو میدهد
- `SECURITY DEFINER` بدون `SET search_path` و بدون فیلتر seller_id
- فیلتر کردن seller_id فقط در UI یا در کد اپلیکیشن بهجای دیتابیس
- اتکا به «چون فلان کوئری WHERE دارد کافاست» — باید در سطح سیاست RLS باشد

# تست پذیرش
- [ ] هر ۶ تست منفی بالا در CI سبز است
- [ ] `pg_policies` برای هر جدول tenant-scoped حداقل دو سیاست SELECT/ALL دارد
- [ ] تست نفوذ psql با دو کاربر واقعی دو فروشنده اجرا و نتیجه صفر تأیید شده

# ارجاعات
- [project-constitution](../project-constitution/SKILL.md) — Definition of Done و مرزها
- [business-guardrails](../business-guardrails/SKILL.md) — GR-01
