---
description: ممیزی خودکار جداسازی مستأجر، سیاست‌های RLS و کنترل‌های دسترسی پایگاه داده.
argument-hint: [--schema public]
---

# هدف
اسکیل `tenant-isolation` و مدل احراز هویت پروژه را بخوان. ممیزی را با دسترسی فقط‌خواندنی اجرا کن و هرگز برای رفع یافته سیاست را خاموش نکن.

## بازرسی‌ها
1. از `pg_catalog` همه جداول دامنه‌ای را بیاب و `seller_id` مفقود را گزارش کن.
2. `relrowsecurity` را کنترل کن و جداولی را که RLS آن‌ها خاموش است بیاب.
3. تعریف Policyها را از `pg_policies` بررسی کن: شرط `USING` و `WITH CHECK` باید tenant-scoped، بسته به عملیات و مبتنی بر عضویت معتبر باشد؛ نبود Policy یا شرط دورزننده بحرانی است.
4. Viewها را از کاتالوگ بیاب و در نسخه‌های پشتیبان بررسی کن `security_invoker = true` داشته باشند؛ View بدون آن می‌تواند سطح دسترسی را دور بزند.
5. توابع `SECURITY DEFINER` را بررسی کن؛ `search_path` باید ثابت و امن باشد و ورودی‌ها اعتبارسنجی شوند.
6. ستون‌های PII، خروجی‌ها و لاگ‌ها را بررسی کن که ماسک، حداقل‌سازی و مجوز دسترسی داشته باشند.
7. علاوه بر کاتالوگ، تست منفی اجرا کن: کاربر مستأجر A نباید با SELECT/INSERT/UPDATE/DELETE به داده مستأجر B دسترسی یابد.

## کوئری‌های راهنما
```sql
-- جداول فاقد seller_id
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r' AND n.nspname = 'public'
  AND NOT EXISTS (
    SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid
      AND a.attname = 'seller_id' AND NOT a.attisdropped
  );

-- جداولی که RLS خاموش است
SELECT schemaname, tablename FROM pg_tables t
JOIN pg_class c ON c.relname = t.tablename
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = t.schemaname
WHERE t.schemaname = 'public' AND NOT c.relrowsecurity;

-- سیاست‌ها برای بازبینی tenant scope
SELECT schemaname, tablename, policyname, cmd, qual, with_check
FROM pg_policies WHERE schemaname = 'public';
```

## گزارش
خروجی را به جدول «یافته / شدت / فایل و خط / اصلاح پیشنهادی» تبدیل کن؛ ارجاع به فایل و خط دقیق را از مخزن استخراج کن و اگر محل کد در دسترس نیست صریحاً «نامشخص» بنویس. یافته بحرانی باید کد خروج غیرصفر بدهد. دست‌کم: جدول بدون `seller_id`، RLS خاموش یا Policy tenant-bypass را بحرانی تلقی کن. در پایان شمار یافته‌ها و دستور بازآزمایی را ذکر کن.
