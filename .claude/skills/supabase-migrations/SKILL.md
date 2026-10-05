---
name: supabase-migrations
description: قواعد ساخت Migrationهای امن، idempotent و قابل Rollback برای Supabase/Postgres؛ شامل نامگذاری فایل، الگوی Expand/Contract و تست اجرای دوباره.
---

# هدف
هر تغییر اسکیمای دیتابیس بهصورت یک فایل Migration نسخهدار، قابل اجرای مکرر و قابل بازگشت ثبت شود تا استقرار بدون Downtime و بدون Divergence بین محیطها انجام شود.

# زمان استفاده
ساخت هر جدول، ایندکس، سیاست RLS، Function یا تغییر ستون — هرگز SQL دستی روی Production.

# قواعد نامگذاری و ساختار فایل
الگو: `YYYYMMDDHHMMSS_<slug>.sql` — مثال: `20250115093000_add_suggestions_rls.sql`

یک نمونه Migration کامل و واقعگرایانه:

```sql
-- 20250115093000_add_suggestions.sql
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

DO $$ BEGIN
  CREATE TYPE public.suggestion_type AS ENUM
    ('cross_sell','bundle','upsell','winback');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE TABLE IF NOT EXISTS public.suggestions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL,
  type        public.suggestion_type NOT NULL,
  payload     jsonb NOT NULL DEFAULT '{}'::jsonb,
  score       numeric(6,3) NOT NULL DEFAULT 0,
  status      text NOT NULL DEFAULT 'draft',
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS suggestions_seller_created_idx
  ON public.suggestions (seller_id, created_at DESC);

ALTER TABLE public.suggestions ENABLE ROW LEVEL SECURITY;

CREATE POLICY suggestions_select_own ON public.suggestions
  FOR SELECT TO authenticated
  USING (seller_id IN (SELECT seller_id FROM public.seller_members WHERE user_id = auth.uid()));

CREATE POLICY suggestions_all_own ON public.suggestions
  FOR ALL TO authenticated
  USING (seller_id IN (SELECT seller_id FROM public.seller_members WHERE user_id = auth.uid()))
  WITH CHECK (seller_id IN (SELECT seller_id FROM public.seller_members WHERE user_id = auth.uid()));

CREATE OR REPLACE FUNCTION public.upsert_suggestion(p_id uuid, p_seller_id uuid, p_payload jsonb)
RETURNS uuid LANGUAGE sql SECURITY INVOKER AS $$
  INSERT INTO public.suggestions (id, seller_id, payload)
  VALUES (p_id, p_seller_id, p_payload)
  ON CONFLICT (id) DO UPDATE SET payload = EXCLUDED.payload, updated_at = now()
  RETURNING id;
$$;

CREATE OR REPLACE FUNCTION public.set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END $$;

DROP TRIGGER IF EXISTS suggestions_set_updated_at ON public.suggestions;
CREATE TRIGGER suggestions_set_updated_at
  BEFORE UPDATE ON public.suggestions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
```

# الگوی Expand/Contract
1. **Expand** — اضافهکردن ساختار جدید بدون شکستن قدیمی:
   ```sql
   ALTER TABLE public.invoices ADD COLUMN IF NOT EXISTS channel text;
   ```
2. **Migrate** — Backfill تدریجی و دوبارهنویسی مسیر خواندن اپلیکیشن:
   ```sql
   UPDATE public.invoices SET channel = 'web'
   WHERE channel IS NULL AND created_at < now() - interval '1 day';
   ```
3. **Contract** — پس از اطمینان (حداقل یک چرخه کامل انتشار)، حذف قدیمیها:
   ```sql
   -- فقط بعد از تأیید هیچ وابستگیای نمانده:
   -- ALTER TABLE public.invoices DROP COLUMN IF EXISTS legacy_flag;
   ```

# ممنوعیتهای مخرب
- `DROP TABLE` / `TRUNCATE` روی داده Production در Migration
- تغییر ستون نوع سنگین (مثل text→uuid) بدون ستون سایه و Backfill
- Lock طولانی روی جدول پرحجم (باید `CREATE INDEX CONCURRENTLY` و تراکنش کوتاه)
- دستکاری دستی داده توسط ادمین بیرون از Migration

# ایدمپوتنسی
- `CREATE TABLE IF NOT EXISTS` / `DROP ... IF EXISTS`
- `ON CONFLICT DO NOTHING` برای Seed و Backfill
- Enum با بلوک `DO $$ ... EXCEPTION WHEN duplicate_object`
- برای Backfill داده، ایندکس یکتا روی `idempotency_key` و اجرای تکرارایمن

# Rollback
هر Migration جفت `down.sql` دارد:

```sql
-- down.sql for 20250115093000
DROP TRIGGER IF EXISTS suggestions_set_updated_at ON public.suggestions;
DROP FUNCTION IF EXISTS public.set_updated_at();
DROP FUNCTION IF EXISTS public.upsert_suggestion(uuid, uuid, jsonb);
DROP POLICY IF EXISTS suggestions_all_own ON public.suggestions;
DROP POLICY IF EXISTS suggestions_select_own ON public.suggestions;
DROP TABLE IF EXISTS public.suggestions;
DROP TYPE IF EXISTS public.suggestion_type;
```

# جداسازی Seed از Migration
Migration فقط ساختار و سیاست است؛ داده نمونه/Seed در فایلهای جدا (`seed/*.sql` یا seed command) و فقط برای محیط dev، هرگز روی Production.

# تست مهاجرت
- اجرای Migration **دوبار پشت سر هم** باید اسکیمای یکسان و بدون خطا بدهد (idempotency test).
- مقایسه `pg_dump --schema-only` قبل و بعد از اجرای دوم → باید بیتبهبیت یکسان باشد.
- اجرای `down.sql` سپس `up` باید حالت اولیه را بازتولید کند.

# چکلیست پیش از کامیت
- [ ] نام فایل با الگوی زمانی + slug مطابقت دارد
- [ ] seller_id + RLS + ایندکس برای جدول tenant-scoped
- [ ] اجرای دوباره بدون خطا (تست idempotency پاس)
- [ ] down.sql نوشته و تست شده
- [ ] بدون عملیات مخرب یا Lock طولانی

# ارجاعات
- [tenant-isolation](../tenant-isolation/SKILL.md) — الگوی RLS
- [project-constitution](../project-constitution/SKILL.md) — Definition of Done
