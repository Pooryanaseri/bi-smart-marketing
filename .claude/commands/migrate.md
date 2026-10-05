---
description: ساخت Migration امن، سازگار و قابل بازگشت همراه با جداسازی مستأجر، RLS و آزمون.
argument-hint: [شرح تغییر پایگاه داده]
---

# هدف
برای تغییر درخواستی ابتدا طرح را در Plan Mode ارائه کن و تا تأیید انسان نگرفته‌ای Migration نساز. اسکیل‌های `supabase-migrations` و `tenant-isolation` را کامل بخوان.

## گام‌ها
1. ساختار مخزن، نسخه Supabase، جداول و Migrationهای پیشین را بخوان؛ جدول تکراری نساز و سازگاری عقب‌رو را حفظ کن.
2. نام فایل را `YYYYMMDDHHMMSS_<slug>.sql` بگذار. Seed را از Migration جدا نگه دار.
3. از Expand/Contract استفاده کن: ابتدا تغییر افزایشی و nullable/سازگار، سپس انتشار کد سازگار، و حذف یا محدودسازی قدیمی در Migration جدا پس از اطمینان.
4. هر جدول دامنه‌ای باید `seller_id uuid NOT NULL REFERENCES sellers(id)`، ایندکس مناسب و RLS هم‌زمان در همان Migration داشته باشد.
5. عملیات مخرب مانند حذف/تغییر نوع ستون، `DROP TABLE` و `TRUNCATE` ممنوع است، مگر تأیید صریح انسانی و نشانگر `-- destructive-approved`؛ پیش از آن Plan، نسخه پشتیبان و Rollback ارائه کن.
6. برای تغییرات، Rollback مستند کن؛ Seed جداگانه و idempotent باشد.
7. روی دیتابیس محلی Migration را دوبار اجرا/بررسی کن، تست‌ها و ممیزی RLS را اجرا کن؛ هیچ‌گاه دیتابیس غیرمحلی را reset نکن.
8. گزارش نهایی شامل فایل، اثر سازگاری، RLS و سیاست‌ها، Rollback، آزمون‌ها و چک‌لیست باشد.

## اسکلت Expand/Contract
```sql
-- 1) Expand: تغییر سازگار، ابتدا nullable
ALTER TABLE public.invoices ADD COLUMN IF NOT EXISTS source_ref text;

-- 2) Backfill به صورت قطعه‌ای با کد/Job تکرارپذیر؛ اینجا فقط قرارداد نمونه است.
-- UPDATE ... WHERE source_ref IS NULL;

-- 3) Contract فقط در Migration بعدی پس از تأیید Backfill و مصرف‌کنندگان.
-- ALTER TABLE public.invoices ALTER COLUMN source_ref SET NOT NULL;
```

## نمونه جدول و RLS
```sql
CREATE TABLE IF NOT EXISTS public.suggestions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id uuid NOT NULL REFERENCES public.sellers(id),
  customer_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS suggestions_seller_created_idx
  ON public.suggestions (seller_id, created_at DESC);
ALTER TABLE public.suggestions ENABLE ROW LEVEL SECURITY;
CREATE POLICY suggestions_tenant_select ON public.suggestions
  FOR SELECT USING (seller_id = (SELECT seller_id FROM public.user_sellers WHERE user_id = auth.uid()));
CREATE POLICY suggestions_tenant_insert ON public.suggestions
  FOR INSERT WITH CHECK (seller_id = (SELECT seller_id FROM public.user_sellers WHERE user_id = auth.uid()));
```
سیاست نمونه باید با مدل نقش/عضویت واقعی پروژه تطبیق یابد؛ نبودن عضویت نباید دسترسی بدهد. تست منفی دو مستأجر الزامی است.
