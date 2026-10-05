# پلتفرم هوش تجاری و بازاریابی هوشمند (Multi-tenant)

پلتفرم BI برای فروشندگان با جداسازی کامل مستأجر (RLS روی `seller_id`) و خروجی‌های قابل‌توضیح.
قانون اساسی پروژه: [`CLAUDE.md`](CLAUDE.md) (GR-01 تا GR-10). کیت Claude در `.claude/` نصب است.

## وضعیت فاز ۱

| بخش | وضعیت |
|---|---|
| اسکیمای هسته + RLS + ایندکس (`20261005000001_core_schema`) | ✅ |
| Inventory Intelligence — سرعت فروش، روز پوشش، موجودی راکد، هشدار تأمین، گردش کند (`…0002`) | ✅ |
| RFM قابل‌توضیح — سگمنت، احتمال ریزش، CLV، خرید بعدی (`…0003`) | ✅ |
| Market Basket — Support/Confidence/Lift با حداقل نمونه، Job ایدمپوتنت (`…0004`) | ✅ |
| داشبورد فارسی RTL (تاریخ جلالی، ارقام فارسی، حالت تیره) | ✅ |
| CI در GitHub Actions (lint، typecheck، ممیزی RLS، seed، job، آزمون‌ها، build) | ✅ |
| Action Engine — کمپین، گروه کنترل پایدار، تأیید انسانی، سنجش افزایشی (`…0005`) | ✅ |
| هویت: `seller_members` + Custom Access Token Hook سوپابیس (`…0006`) | ✅ |
| ارسال واقعی پیامک: صف خروجی، تلاش مجدد، صف مرده، رسید تحویل، لغو اشتراک (`…0007`) | ✅ (ارائه‌دهنده واقعی خاموش تا تنظیم شما) |
| سخت‌سازی امنیتی پس از بازبینی مستقل (`…0008`، [گزارش](docs/reviews/2026-10-05-security-and-database.md)) | ✅ |
| لغو فوری دسترسی و تاریخچه رضایت (`…0009`) | ✅ |
| ثبت ممیزی فقط‌افزودنی با زنجیره هش (`…0010`) | ✅ |
| عکس شبانه تحلیل‌ها (RFM و موجودی) و بهینه‌سازی جست‌وجوی مستأجر (`…0011`، `…0012`) | ✅ |
| مرز روز تحلیل به وقت تهران (`…0013`) | ✅ |
| حذف و ناشناس‌سازی داده شخصی مشتری (`…0014`) | ✅ |
| کاربران ورود کم‌امتیاز برای برنامه و Jobها (`…0015`) | ✅ |
| پرداخت، استقرار روی Vercel/Supabase، موارد باز گزارش بازبینی | ⏳ فاز بعد |

## راه‌اندازی محلی

پیش‌نیاز: Node 22 و PostgreSQL 15+ (یا Supabase).

```bash
npm install
cp .env.example .env.local      # DATABASE_URL و JWT_SECRET را پر کنید
npm run db:shim                 # فقط Postgres محلی: نقش‌ها و auth.jwt() مثل Supabase
npm run migrate                 # اعمال migrationها
npm run db:login-roles          # رمز کاربران ورود app_runtime و app_jobs (از APP_*_DB_PASSWORD در .env.local)
npm run seed                    # داده نمونه فارسی (idempotent)
npm run job:affinity -- --as-of=2026-10-01   # ذخیره قواعد فعال سبد خرید
npm run demo:campaigns          # اجرای سه کمپین نمونه از مسیر واقعی گردش کار
npm run job:nightly               # عکس شبانه RFM/موجودی + قواعد سبد خرید (هر شب یک بار)
MESSAGING_ENABLED=true npm run job:outbox    # ارسال صف پیام‌ها (پیش‌فرض: sandbox → .outbox/sandbox.jsonl)
npm run audit:rls               # ممیزی RLS — باید RESULT: PASS بدهد
npm test                        # آزمون‌های جداسازی، تحلیل، seed و migration
DEV_LOGIN_ENABLED=true ANALYTICS_AS_OF=2026-10-01 npm run dev
```

**روز تحلیل** بر اساس تقویم تهران است: تحلیل «تا تاریخ X» یعنی همه داده‌ها پیش از ساعت ۰۰:۰۰ به وقت تهرانِ روز X.
داده نمونه به تاریخ **۲۰۲۶-۱۰-۰۱** (۹ مهر ۱۴۰۵) لنگر شده است؛ برای دیدن همان سناریوها `ANALYTICS_AS_OF=2026-10-01` را تنظیم کنید.

| فرمان | کار |
|---|---|
| `npm run migrate` / `migrate:down` / `migrate:status` | اعمال / برگرداندن آخرین / وضعیت migrationها |
| `npm run seed` | upsert داده نمونه؛ فقط روی پایگاه داده محلی |
| `npm run demo:campaigns` | کمپین‌های نمونه: بازگشت (سنجیده‌شده)، تخفیف VIP (رد با GR-06)، فروش مکمل (منتظر تأیید شما) |
| `npm run job:analytics` / `job:nightly` | ساخت عکس روزانه RFM و موجودی برای هر فروشنده (ایدمپوتنت؛ `--force` برای بازمحاسبه) / همراه با سبد خرید |
| `npm run job:outbox` | کارگر ارسال پیام؛ بدون `MESSAGING_ENABLED=true` هیچ پیامی نمی‌فرستد |
| `npm run job:affinity` | Job ذخیره قواعد Market Basket برای هر فروشنده (با claim همان فروشنده، تا ۳ تلاش) |
| `npm run audit:rls` / `audit:rls:json` | ممیزی فقط‌خواندنی RLS |
| `npm test` | همه آزمون‌ها (`tests/*.test.mjs`) |
| `npm run lint` / `typecheck` / `build` | کیفیت کد و build |

## معماری (Modular Monolith)

```
supabase/migrations/   قواعد کسب‌وکار و امنیت در SQL (منبع واحد حقیقت)
supabase/local/        shim محلی Supabase (فقط توسعه؛ migration نیست)
src/modules/inventory/              قرارداد ماژول هوش موجودی
src/modules/customer-intelligence/  قرارداد ماژول RFM
src/modules/recommender/            قرارداد ماژول سبد خرید (Market Basket)
src/modules/action-engine/          قرارداد موتور اقدام و کمپین‌ها
src/lib/db.ts          تنها مسیر دسترسی runtime به پایگاه داده (withTenant)
src/lib/auth.ts        اعتبارسنجی JWT (HS256)
app/                   داشبورد Next.js (App Router)
scripts/               migrate، seed، audit-rls، jobs/
tests/                 node:test روی پایگاه داده واقعی
```

### جداسازی مستأجر (GR-03)
- هر جدول دامنه `seller_id NOT NULL`، RLS و چهار policy جدا (select/insert/update/delete) دارد که فقط به `app.current_seller_id()` — یعنی claim امضاشده `seller_id` در JWT — وابسته است.
- trigger `app.enforce_seller_id` هنگام INSERT مقدار ارسالی کلاینت را با claim جایگزین می‌کند و تغییر `seller_id` در UPDATE را رد می‌کند.
- کلیدهای خارجی ترکیبی `(seller_id, …_id)` ارجاع بین مستأجرها را حتی برای نویسنده‌های ممتاز غیرممکن می‌کنند.
- runtime هرگز با دسترسی اتصال کار نمی‌کند: `withTenant` در هر تراکنش `SET LOCAL ROLE authenticated` و claimهای تأییدشده را نصب می‌کند.
- در Supabase، claim `seller_id` باید با **Custom Access Token Hook** (سمت سرور) اضافه شود؛ هرگز از `user_metadata` که کاربر می‌تواند تغییر دهد.
- `anon` به هیچ جدول یا تابع تحلیلی دسترسی ندارد.

### فاکتور معتبر (GR-08)
`v_valid_invoices` (با `security_invoker`) تنها تعریف «فاکتور معتبر» است: `cancelled`، `fraudulent` و `invalid` حذف می‌شوند. تحلیل‌ها فقط `completed` را خرید حساب می‌کنند؛ `returned` فقط در نرخ مرجوعی می‌آید.

### قواعد هوش موجودی (پیش‌فرض‌ها در `analytics_settings` قابل تنظیم برای هر فروشنده)

| قاعده | شرط |
|---|---|
| موجودی راکد | `on_hand > 0` و `days_no_sale ≥ 60` |
| هشدار تأمین | `velocity > 0` و (`on_hand ≤ 0` یا `days_of_cover ≤ 14`) و روند صعودی/ثابت |
| گردش کند | `on_hand > 0`، راکد نیست و `velocity` < صدک ۲۰ فروشگاه |

### سگمنت‌های RFM (اولین قاعده منطبق)

| ترتیب | سگمنت | شرط پیش‌فرض |
|---|---|---|
| ۱ | Churned | recency > ۱۸۰ روز |
| ۲ | At Risk | recency > ۹۰ روز |
| ۳ | New | حداکثر ۲ خرید معتبر |
| ۴ | VIP | recency ≤ ۴۵ و frequency ≥ ۴ در سال و monetary ≥ صدک ۷۵ فروشگاه |
| ۵ | Opportunity | سایر مشتریان فعال |

### سبد خرید / فروش مکمل
برای قاعده A ⇒ B روی فاکتورهای معتبر ۱۸۰ روز اخیر: `Support = n_AB/|T|`، `Confidence = n_AB/n_A`، `Lift = Confidence/(n_B/|T|)`.
قاعده فقط وقتی **فعال** است که `n_AB ≥ 5` (حداقل حجم نمونه) و `Lift > 1` باشد. رتبه‌بندی:
`Score = 0.4·(سود واحد B نرمال‌شده) + 0.4·Confidence + 0.2·1[B موجود است]` (وزن‌ها در `analytics_settings`).
`refresh_product_affinity_rules(as_of)` قواعد فعال را در `product_affinity_rules` ذخیره می‌کند؛ هر اجرا با `idempotency_key = market_basket:<as_of>` در `job_runs` ثبت می‌شود و اجرای تکراری نتیجه قبلی را برمی‌گرداند (GR-04).

### موتور اقدام و کمپین‌ها
گردش کار در SQL و با تریگر قفل شده است:
`draft → pending_approval → approved → running → completed → measured` (و `rejected → draft`، `cancelled`).

| مرحله | قاعده |
|---|---|
| ارسال برای تأیید (`submit_campaign`) | مخاطب از RFM ساخته و منجمد می‌شود؛ گروه کنترل پایدار = `md5(campaign:customer)` مود ۱۰۰؛ بدون رضایت/آرشیو → کنار گذاشته |
| | **GR-05:** واژه‌های مهلت/فوریت فقط با رویداد واقعی آینده در `events_calendar`؛ آمار ساختگی و تایمر همیشه رد |
| | **GR-06:** برای تخفیف `ΔNetProfit مورد انتظار = Σ[p1·AOV·(m−d) − p0·AOV·m] − هزینه پیام` باید مثبت باشد (`p0 = min(1, W/IPI)`) |
| | **GR-07:** مشوق، تخفیف بزرگ، ارسال انبوه، محتوای حساس یا ریسک ≥ ۷۰ → تأیید انسانی؛ محتوا پس از ارسال قفل می‌شود |
| تأیید (`decide_campaign`) | فقط JWT با `seller_role = owner`؛ رد کردن دلیل می‌خواهد؛ Job و ماشین نمی‌توانند تأیید کنند |
| ارسال (`dispatch_campaign`) | Kill Switch (`messaging_enabled`، پیش‌فرض خاموش)، ساعت سکوت ۲۲ تا ۸ تهران، سقف روزانه، بررسی دوباره رضایت؛ هر (کمپین، مشتری) یک کلید idempotency |
| سنجش (`measure_campaign`) | Intent-to-treat؛ `ΔNetProfit = n_t·(میانگین آزمون − میانگین کنترل) − هزینه پیام`؛ z نرخ تبدیل؛ نمونه کمتر از ۱۰ در هر گروه → «نمونه ناکافی» |

### ارسال پیامک و لغو اشتراک
`campaign_logs` صف خروجی (outbox) است: `queued → sending → sent → delivered`.
- **دو کلید قطع:** متغیر محیطی سراسری `MESSAGING_ENABLED=true` و `messaging_settings.messaging_enabled` هر فروشنده؛ هر دو پیش‌فرض خاموش‌اند.
- **ایمن در برابر خرابی:** هر پیام با «اجاره» ۵ دقیقه‌ای برداشته می‌شود؛ اگر کارگر وسط کار از کار بیفتد، پس از انقضا دوباره برداشته می‌شود. گزارش تکراری بی‌اثر است.
- **تلاش مجدد:** شکست ارائه‌دهنده → ۱، ۲ و ۴ دقیقه بعد؛ پس از ۳ تلاش → `failed` (صف مرده، بدون تکرار خودکار).
- **هنگام ارسال دوباره بررسی می‌شود:** رضایت، ساعت سکوت و فعال بودن کمپین.
- **لغو اشتراک:** انتهای هر پیام پیوند `/u/<token>` (امضای HMAC با `OPT_OUT_SECRET`) می‌آید. باز کردن پیوند کاری نمی‌کند؛ با زدن دکمه، رضایت فوراً خاموش و همه پیام‌های در صف آن مشتری لغو می‌شود.
- **رسید تحویل:** `POST /api/webhooks/sms` با سرآیند `x-webhook-secret`؛ تکراری‌ها بی‌اثرند.
- مسیرهای عمومی فقط با نقش `app_public_actions` به دو تابع `opt_out_by_log` و `record_delivery_status` دسترسی دارند؛ `anon` و `authenticated` نه.
- ارائه‌دهنده‌ها: `sandbox` (پیش‌فرض) و `kavenegar` (`SMS_PROVIDER=kavenegar` + `KAVENEGAR_API_KEY`).

### نقش‌های پایگاه داده
| نقش | کاربرد |
|---|---|
| `authenticated` | کاربر نهایی (مالک یا کارمند)؛ فقط از طریق RLS و توابع بدون پارامتر زمان |
| `app_definer` | مالک توابع گردش کار؛ بدون BYPASSRLS، با policy محدود به فروشنده توکن |
| `app_worker` | Jobهای مورد اعتماد (صف ارسال، سبد خرید، دمو)؛ تنها نقشی که `claim_outbox_batch`، `report_send_result`، `refresh_product_affinity_rules` و `app.*_at` را اجرا می‌کند |
| `app_public_actions` | پیوند لغو اشتراک و رسید تحویل، پس از بررسی امضا در سرور |
| `supabase_auth_admin` | فقط قلاب صدور توکن |
| `app_runtime` (ورود) | اتصال برنامه وب (`RUNTIME_DATABASE_URL`). به‌تنهایی به هیچ جدولی دسترسی ندارد؛ فقط می‌تواند به `authenticated` یا `app_public_actions` تغییر نقش دهد |
| `app_jobs` (ورود) | اتصال Jobها (`JOBS_DATABASE_URL`). فقط می‌تواند به `app_worker` تغییر نقش دهد؛ فهرست فروشندگان فعال را از `job_active_sellers()` می‌گیرد |

**اتصال‌ها (بازبینی M-05):** برنامه و Jobها دیگر با کاربر مدیر (superuser) وصل نمی‌شوند. هر دو کاربر ورود `NOINHERIT` هستند، مالک هیچ شیئی نیستند و نمی‌توانند به `app_definer`، `supabase_auth_admin` یا مالک migration تبدیل شوند. در production، `RUNTIME_DATABASE_URL` و `JOBS_DATABASE_URL` الزامی‌اند و برنامه اگر اتصالش superuser، BYPASSRLS یا CREATEROLE باشد درخواستی سرویس نمی‌دهد (در توسعه فقط هشدار). `DATABASE_URL` (مدیر) فقط برای migrate، seed، ممیزی، تنظیم رمزها و ورود آزمایشی محلی است. روی Supabase رمزها را با `ALTER ROLE app_runtime PASSWORD '…'` در SQL Editor تنظیم و رشته اتصال را با همان کاربر بسازید. برگرداندن `0015` فقط تابع این پایگاه داده را حذف می‌کند و به نقش‌ها دست نمی‌زند، چون نقش‌ها در کل خوشه مشترک‌اند و برگرداندن در یک پایگاه داده نباید ورود بقیه را قطع کند؛ دستور حذف دستی نقش‌ها در سربرگ همان migration آمده است.

برگرداندن migration صف ارسال (`0007`) وقتی وضعیت ارسال وجود دارد رد می‌شود؛ پس از بایگانی `campaign_logs`: `node scripts/migrate.mjs down --allow-data-loss`.

### لغو فوری دسترسی و تاریخچه رضایت
- برای نشست کاربر نهایی، `app.current_seller_id()` فقط وقتی فروشنده توکن را می‌پذیرد که کاربر **همین حالا** عضو فعال آن باشد و فروشنده فعال باشد؛ نقش (مالک/کارمند) هم از `seller_members` خوانده می‌شود. لغو عضویت، تنزل نقش یا تعلیق فروشنده بدون انتظار برای انقضای توکن اعمال می‌شود و کاربر صفحه «دسترسی شما فعال نیست» را می‌بیند.
- نقش‌های سرور (`app_worker`، `app_definer`) که فقط با `SET ROLE` در سرور قابل دسترس‌اند، با claim کار خودشان کار می‌کنند؛ تصمیم بر اساس نقش پایگاه داده است نه claim.
- `consent_events` تاریخچه فقط‌افزودنی همه تغییرات رضایت است (چه کسی، از کجا، با چه مدرکی). لغو رضایت همیشه آزاد است؛ بازگرداندن فقط با `record_consent_opt_in(customer, evidence)` توسط مالک و با مدرک نوشتاری؛ `archived_for_marketing` برگشت‌ناپذیر است. seed هرگز رضایت ذخیره‌شده را بازنویسی نمی‌کند.

### عکس شبانه تحلیل‌ها
`customer_metrics_daily` و `inventory_metrics_daily` خروجی `customer_rfm()` و `inventory_intelligence()` را برای هر (فروشنده، روز) نگه می‌دارند. داشبورد آخرین عکسِ تا تاریخ تحلیل را می‌خواند و فقط اگر هنوز عکسی نباشد زنده محاسبه می‌کند؛ منبع و زمان محاسبه داده در سربرگ داشبورد نمایش داده می‌شود (Data Freshness). نام، اطلاعات تماس و رضایت مشتری در عکس ذخیره نمی‌شوند و همیشه زنده خوانده می‌شوند. عکس‌های قدیمی‌تر از ۹۰ روز پاک می‌شوند. زمان‌بندی پیشنهادی: هر شب پس از ساعت ۰۰:۳۰ به وقت تهران، `npm run job:nightly`.

### ثبت ممیزی (Audit Log)
- `audit_log` با تریگرهای پایگاه داده پر می‌شود، پس هیچ مسیر کدی نمی‌تواند از آن بگذرد: ایجاد و هر تغییر کمپین (از جمله تأیید/رد با دلیل)، تنظیمات پیام‌رسانی و Kill Switch، تنظیمات تحلیل، رویدادهای تقویم، عضویت‌ها و وضعیت فروشگاه. تغییرات رضایت در `consent_events` جداگانه ثبت می‌شوند.
- هر ردیف: چه کسی (شناسه و نقش: مالک، کارمند، کار خودکار یا سامانه)، چه کاری، و وضعیت قبل/بعد — فقط از فهرست ستون‌های مشخص؛ اطلاعات شخصی مشتری ثبت نمی‌شود.
- فقط‌افزودنی برای همه، حتی ابرکاربر پایگاه داده (تریگر جلوی UPDATE/DELETE/TRUNCATE را می‌گیرد). هر ردیف هش ردیف قبلی را دارد؛ `public.verify_audit_chain()` زنجیره را بازمحاسبه و اولین ردیف دست‌کاری‌شده را گزارش می‌کند. داشبورد مالک وضعیت زنجیره و رویدادهای اخیر را نشان می‌دهد.
- برگرداندن migration `0010` با وجود ردیف ممیزی رد می‌شود (ابتدا خروجی بگیرید، سپس `--allow-data-loss`).

### حذف و ناشناس‌سازی داده مشتری
- `public.erase_customer(customer, reason)`: فقط مالک و فقط با دلیل نوشتاری (دست‌کم ۵ نویسه). در داشبورد: جزئیات «چرا؟» هر مشتری ← «حذف و ناشناس‌سازی».
- برگشت‌ناپذیر: نام، نام خانوادگی، تلفن، ایمیل، تاریخ تولد و شهر پاک می‌شوند؛ کد مشتری به `erased-<۱۲ نویسه هش>` تغییر می‌کند؛ رضایت خاموش و `archived_for_marketing` روشن می‌شود؛ پیام‌های در صف با دلیل `erased` لغو می‌شوند.
- فاکتورها (سند مالی)، آمار RFM/سبد خرید و تاریخچه رضایت (مدرک قانونی، بدون اطلاعات تماس) بدون نام باقی می‌مانند.
- تریگر پایگاه داده: پس از حذف، هیچ‌کس (حتی ابرکاربر) نمی‌تواند اطلاعات شناسایی را دوباره وارد کند؛ `erased_at` فقط از داخل همین تابع قابل تنظیم است. seed مشتری حذف‌شده را بازنویسی نمی‌کند.
- در ثبت ممیزی رویداد `customer.erased` با کاربر، زمان و دلیل — بدون هیچ داده شخصی — ثبت می‌شود. اجرای دوباره بی‌اثر است (`already_erased`).
- برگرداندن migration `0014` فقط سازوکار را برمی‌دارد؛ داده حذف‌شده برنمی‌گردد.

### هویت و نقش‌ها
`seller_members` کاربر را به فروشنده با نقش `owner` یا `staff` وصل می‌کند. تابع `public.custom_access_token_hook` (قرارداد Custom Access Token Hook سوپابیس) هنگام صدور توکن `seller_id` و `seller_role` را از همین جدول می‌گذارد؛ مقدار ارسالی کلاینت دور ریخته می‌شود. فعال‌سازی در سوپابیس: Authentication → Hooks → Custom Access Token → `public.custom_access_token_hook`.
به جای سیاست `USING (true)` که مستندات سوپابیس پیشنهاد می‌کند (و `CLAUDE.md` ممنوع کرده)، hook از نوع `SECURITY DEFINER` است و فقط `supabase_auth_admin` اجازه اجرایش را دارد.
ورود آزمایشی (`/api/dev-login`) هم از همین hook استفاده می‌کند؛ هیچ `seller_id` ثابتی در کد برنامه نیست.
رفتار مشتریان پس از کمپین نمونه «بازگشت» در seed **مصنوعی** است تا سنجش داده واقعی برای محاسبه داشته باشد.

هر ردیف خروجی هر سه موتور ستون `evidence` (JSON) دارد: آستانه‌ها، اعداد و قاعده‌ای که فعال شد (GR-09). داشبورد همین شواهد را به فارسی نشان می‌دهد.

## Rollback (GR-10)
هر migration بخش `-- +migrate Up` و `-- +migrate Down` دارد و در یک تراکنش اجرا می‌شود.
`npm run migrate:down` آخرین migration را برمی‌گرداند (`--steps=N` یا `--all`). `down` و `seed` فقط روی پایگاه داده محلی اجرا می‌شوند مگر با `--allow-nonlocal` صریح، و در `NODE_ENV=production` همیشه رد می‌شوند. آزمون `tests/migrations.test.mjs` چرخه up → down → up را روی `TEST_MIGRATIONS_DATABASE_URL` جداگانه بررسی می‌کند.
