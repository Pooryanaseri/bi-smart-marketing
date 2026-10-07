# هم‌راستاسازی با پرامپت کامل پروژه (PDF، ۲۲ بخش)

مرجع: «پرامپت Claude Code — ساخت پلتفرم هوش تجاری و بازاریابی هوشمند». کار تا مایگریشن `0016` طبق `CLAUDE.md` (نسخه فشرده همین PDF) پیش رفته بود. از این پس کار فاز به فاز طبق PDF انجام می‌شود و هر فاز با گزارش «تأییدشده با اجرا / فرض» بسته می‌شود.

## وضعیت بخش‌ها

| بخش PDF | وضعیت | کجا |
|---|---|---|
| ۱. قوانین بررسی و اجرا | رعایت می‌شود | گزارش هر مرحله؛ migration برگشت‌پذیر؛ آستانه‌ها قابل تنظیم (`analytics_settings`، `messaging_settings`) |
| ۲. معماری | Modular Monolith | `src/modules/*`؛ Job‌ها در `scripts/jobs`؛ Kill Switch |
| ۳. مدل داده | فاز ۰ کامل شد (`0017`) | جدول‌های هسته + ستون‌های PDF؛ جدول‌های فازهای بعد هنوز نه (پایین) |
| ۴. کیفیت داده و Ingestion | فاز ۰ کامل شد (`0017`) | `public.import_batch`، `/import`، `data_quality_summary` |
| ۵. Customer Intelligence | هم‌راستا شد (`0018`): امتیاز ۱ تا ۵ و سگمنت‌های PDF + «سایر» | `public.customer_rfm` |
| ۶. Inventory Intelligence | هم‌راستا شد (`0018`): Dead Stock ۹۰ روز، Restock با reorder_point، ارزش موجودی؛ تقاضای پیش‌بینی‌شده در برابر موجودی، فصلی‌بودن دسته و اثر رویدادهای تقویم (`0034`) | `inventory_intelligence`، `forecast_restock_signals`، `seasonal_profile` |
| ۷. Market Basket | انجام شده؛ پیشرفته (`0035`): معناداری فیشر + BH، بازه Lift، پایداری، دسترس‌پذیری، قواعد دسته، باندل | `market_basket_rules`، `basket_rule_significance`، `bundle_candidates` |
| ۸. سودآوری و Price Intelligence | دروازه GR-06؛ هزینه کیف پول در سود خالص (`0026`)؛ امتیاز حساسیت قیمت و اثر آن بر نردبان (`0029`) | `v_valid_invoices`، `price_sensitivity` |
| ۹. Referral | انجام شد (`0031`): واجدشرایط‌بودن، دعوت تأییدشده، هدیه خرید اول، نگه‌داشتن و آزادسازی پاداش، سقف، انقضا، برگشت در مرجوعی، ضدتقلب و بازبینی دستی، KPI | `referral_*`، `process_referrals` |
| ۱۰. Tone | پروفایل لحن هر سگمنت (`0020`) و قالب فارسی متن هر نوع پیشنهاد (`0021`) | `generate_suggestions` |
| ۱۱. Urgency و Calendar | ضد فوریت جعلی و اتصال به تقویم انجام شده؛ فعال‌سازی خودکار نه | فاز ۲ |
| ۱۲. Wallet و Loyalty | دفتر کیف پول (`0023`): شارژ، برداشت، انقضا، برگشت، ایدمپوتنسی، ممیزی موجودی؛ پله شارژ نردبان با دروازه GR-06 و کمپین (`0024`)؛ باشگاه مشتریان (`0030`): امتیاز، رده، آستانه، مزایا، انقضای امتیاز و رده، اعلان ارتقا | `wallet_*`، `loyalty_*` |
| ۱۳. Campaign و Control Group | انجام شده؛ قواعد شمول/عدم شمول کامل‌تر (`0021`) | `campaigns`، `campaign_assignments`، `measure_campaign` |
| ۱۴. Decision و Action Engine | کمپین‌ها و Smart Suggestions با ریسک، تأیید، انقضا و «بدون اقدام» (`0020`)؛ اجرای پیشنهادهای تأییدشده از مسیر کمپین (`0021`)؛ پله شارژ کیف پول (`0024`) و تخفیف هدفمند (`0025`) با دروازه GR-06 و تأیید دوگانه مالک؛ کل نردبان PDF اجرا می‌شود | `smart_suggestions` |
| ۱۵. Learning Loop | سنجش کمپین؛ نردبان تشدید در پیشنهادها (`0020`)؛ ثبت نتیجه ۷روزه هر پیشنهاد با ستون‌های PDF (`0021`)؛ مقایسه با انتظار و خوداصلاحی پارامترها با تأیید مالک (`0036`) | `action_outcome_logs`، `record_suggestion_outcomes`، `uplift_analysis`، `propose_corrections` |
| ۱۶. Internal Benchmark | انجام شد (`0019`): تجمیع شبانه، قاعده حداقل ۵ فروشگاه با RLS | `market_stats`، `my_benchmark` |
| ۱۷. رقبا و Ghost Shopper | بخش ۱ (`0038`): ردیابی و ثبت دستی/CSV، هشدار سودمحور بدون تغییر خودکار قیمت، صف، محدودیت درخواست، Backoff، Circuit Breaker، Kill Switch و تأییدیه قانونی؛ بخش ۲ (`0039`): آماده اتصال API رسمی فقط با تنظیمات (آداپتور `http_json`، کلید فقط در محیط Worker، بررسی زمان‌بندی‌شده، ابزار آزمایش)؛ Ghost Shopper منتظر بررسی قانونی | `competitor_tracking`، `competitor_alerts`، `/competitors` |
| ۱۸. KPI | چارچوب کامل (`0028`): مشتری، فروش، سود، موجودی، پیشنهاد، عملیاتی با تعریف و شواهد؛ شاخص‌های بدون داده با دلیل؛ KPI رفرال در فاز ۳ | `kpi_summary`، `/kpi` |
| ۱۹. امنیت و حریم خصوصی | عمده موارد انجام شده؛ رضایت جدا برای پیامک و ایمیل (`0022`) | RLS، نقش‌ها، کاربر کم‌امتیاز، ممیزی، رضایت هر کانال، حذف داده، ورود واقعی |
| ۲۰. API و Job | REST API v1 برای Customers، Analytics، Suggestions، Campaigns، Wallet، Inventory (`docs/api.md`)؛ Idempotency-Key برای هر نوشتن (`0027`)؛ Loyalty/Referral (فاز ۳) و Competitors (فاز ۵، `0038`)؛ Job‌های شبانه ایدمپوتنت و tenant-aware | `app/api/v1`، `src/lib/api.ts` |
| ۲۱. مدل‌سازی، UI، تست، Observability | فاز ۴ بخش ۱ (`0032`): ثبت مدل‌ها، مدل ریزش لجستیک با تقسیم زمانی، کالیبراسیون، قهرمان/چالشگر، جایگزین قاعده، حداقل داده، توضیح، PSI و ارزیابی زنده؛ بخش ۲ (`0033`): خرید ۳۰ روز آینده و CLV ۱۸۰ روزه روی همان چارچوب؛ بخش ۳ (`0034`): پیش‌بینی فروش هفتگی با آزمون روش‌ها، فصلی‌بودن دسته‌ها، اثر رویدادها و سیگنال تأمین؛ بخش ۴ (`0035`): سبد پیشرفته (فیشر، BH، بازه Lift، پایداری، دسته‌ها) و باندل با قیمت‌گذاری GR-06 و تصمیم مالک؛ بخش ۵ (`0036`): تحلیل Uplift هر بخش و خوداصلاحی با تأیید مالک. فاز ۴ کامل شد؛ پس از آن (`0037`): p0 دروازه‌های GR-06 از مدل خرید بعدی و فروش مکمل فقط از جفت‌های معنادار | `ml_models`، `/models`، `job:train-models` |

## فاز ۰ (این مرحله) — نگاشت مدل داده PDF

| موجودیت PDF | وضعیت |
|---|---|
| Sellers | `industry, city, region, timezone, currency` اضافه شد؛ `active` همان `status` است |
| Customers | `region, referral_code, referred_by_customer_id` اضافه شد. `consent_for_sms/email` = `consent_sms/consent_email` (`0022`). امتیازهای مشتق (`r_score`…`churn_probability`, `lifecycle_segment`) عمداً ستون نیستند و در `customer_metrics_daily` (عکس شبانه) نگه داشته می‌شوند تا یک مرجع محاسبه باشد |
| Invoices | `campaign_id` اضافه شد؛ `referral_id` با جدول رفرال در فاز ۳ |
| Invoice Items | `unit_cost` = `cost_price`؛ `total_price` محاسبه‌پذیر است (`quantity × unit_price − discount`) |
| Products | `season, reorder_point, target_stock` اضافه شد؛ `purchase_price/selling_price` = `cost_price/sale_price`؛ `stock_quantity` از `inventory_events` محاسبه می‌شود؛ `last_sold_at` در تحلیل موجودی |
| Inventory Events | `unit_cost, source, invoice_id` اضافه شد |
| Customer Events | جدول ساخته شد (فقط‌افزودنی برای مستأجر) |
| Smart Suggestions (`0020`)، Wallet (`0023`)، Market Stats (`0019`) | انجام شد |
| Loyalty، Referral Logs، Competitor Tracking | فاز ۳ (`0030`، `0031`) و فاز ۵ (`0038`) |
| Audit Logs | `audit_log` (زنجیره هش)؛ `ip_address/user_agent` در فاز ۲ با API |
| Events Calendar | موجود؛ ستون‌های `region, activation_offset_days…` در فاز ۲ |
| Action Outcome Logs | ستون‌های سطح پیشنهاد اضافه شد (`0021`) |

## تصمیم‌های باز (نیاز به تأیید)
1. **RFM:** طبق PDF پیاده شد (`0018`). نتیجه در داده نمونه: حدود نیمی از مشتریان «سایر» هستند و بیشتر مشتریان تازه (خرید ۱ تا ۲ ماه پیش یا دو خرید) «New» نمی‌شوند، چون PDF برای New، R=5 و F=1 می‌خواهد. اگر فروشنده بخواهد، آستانه‌های F و دامنه M قابل تنظیم‌اند.
2. **تاریخ شمسی در ورود داده:** فعلاً فقط تاریخ میلادی ISO پذیرفته می‌شود.
3. **ارز:** مبالغ به واحد فروشنده (پیش‌فرض تومان) ذخیره می‌شوند؛ ورودی ریالی تبدیل می‌شود.
