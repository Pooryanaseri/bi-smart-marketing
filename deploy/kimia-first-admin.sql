-- پس از ایجاد مدیر در حالت local، در ترمینال خصوصی npm run password:set -- --login EMAIL_OR_MOBILE اجرا کنید.
-- پس از نصب kimia-team.sql فقط یک بار در SQL Editor اجرا کنید.
-- در صفحهٔ /login?team=1 روش ورود تیم را ببینید.
-- اگر «پیکربندی نشده» می‌بینید، ابتدا ورود را روی سرور فعال کنید و دوباره صفحه را ببینید.
-- استفاده از SQL Editor در Supabase به‌تنهایی روش ورود را مشخص نمی‌کند.
-- مقدارها را فقط در ویرایشگر خصوصی خود بین دو علامت نقل‌قول بنویسید.
-- برای local شناسهٔ آخر خالی بماند. موبایل و ایمیل باید جدید و متعلق به یک مدیر باشند.
-- برای supabase شناسهٔ حساب مستقل و تأییدشدهٔ Authentication → Users لازم است.
-- برای ورود از هر دو راه، هر دو نشانی را وارد کنید. حداقل یکی لازم است.
BEGIN;
SET LOCAL lock_timeout='5s';
DO $setup$
DECLARE
  login_mode text := '';  -- local یا supabase
  mobile text := '';      -- شماره همراه مدیر با ارقام انگلیسی
  mail text := '';        -- ایمیل مدیر
  auth_uid text := '';    -- فقط برای supabase
BEGIN
  login_mode := lower(btrim(coalesce(login_mode,'')));
  mobile := translate(btrim(coalesce(mobile,'')), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789');
  mail := btrim(coalesce(mail,''));
  auth_uid := btrim(coalesce(auth_uid,''));
  IF login_mode = '' OR login_mode = 'پیکربندی نشده' THEN
    RAISE EXCEPTION 'مقدار login_mode را از /login?team=1 بخوانید. اگر ورود پیکربندی نشده، ابتدا آن را روی سرور فعال کنید.';
  ELSIF login_mode NOT IN ('local','supabase') THEN
    RAISE EXCEPTION 'مقدار login_mode فقط local یا supabase است.';
  ELSIF login_mode='local' AND auth_uid<>'' THEN
    RAISE EXCEPTION 'در حالت local مقدار auth_uid را خالی بگذارید.';
  ELSIF login_mode='supabase' AND auth_uid !~* '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' THEN
    RAISE EXCEPTION 'در حالت supabase مقدار auth_uid باید UUID حساب مدیر از Authentication → Users باشد.';
  END IF;
  IF mobile='' AND mail='' THEN
    RAISE EXCEPTION 'شماره همراه یا ایمیل مدیر را در mobile یا mail وارد کنید.';
  END IF;
  IF to_regprocedure('app.kimia_first_admin(text,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'ابتدا فایل deploy/kimia-team.sql را کامل اجرا کنید.';
  END IF;
  IF mobile<>'' AND mobile !~ '^(09[0-9]{9}|[+]989[0-9]{9})$' THEN
    RAISE EXCEPTION 'شماره همراه را به شکل 09 و ۹ رقم بعد از آن بنویسید';
  END IF;
  PERFORM app.kimia_first_admin(nullif(mobile,''),nullif(auth_uid,'')::uuid,nullif(mail,''));
END
$setup$;
COMMIT;
SELECT 'kimia_admin_ok' AS installation_status;
