-- پس از نصب kimia-team.sql فقط یک بار در SQL Editor اجرا کنید.
-- در صفحهٔ /login?team=1 روش ورود تیم را ببینید.
-- چهار مقدار زیر را فقط در ویرایشگر خصوصی خود وارد کنید.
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
  IF login_mode NOT IN ('local','supabase') OR (login_mode='local') <> (auth_uid='') THEN
    RAISE EXCEPTION 'روش ورود و شناسهٔ حساب را بررسی کنید';
  END IF;
  IF mobile<>'' AND mobile !~ '^(09[0-9]{9}|[+]989[0-9]{9})$' THEN
    RAISE EXCEPTION 'شماره همراه را به شکل 09 و ۹ رقم بعد از آن بنویسید';
  END IF;
  PERFORM app.kimia_first_admin(nullif(mobile,''),nullif(auth_uid,'')::uuid,nullif(mail,''));
END
$setup$;
COMMIT;
SELECT 'kimia_admin_ok' AS installation_status;
