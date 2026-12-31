# REST API v1 (PDF §20)

پایه: `/api/v1`. همه پاسخ‌ها JSON هستند: موفق `{ "data": … }`، خطا `{ "error": { "code", "message" } }`.

## احراز هویت و قواعد مشترک
- `Authorization: Bearer <access token>` (همان توکن Supabase Auth) یا کوکی نشست. `seller_id` فقط از توکن خوانده می‌شود؛ هر کوئری با نقش `authenticated` و RLS اجرا می‌شود، پس هر فروشنده فقط داده خودش را می‌بیند (ردیف فروشنده دیگر = 404).
- هر درخواست نوشتنی (POST) سرآیند `Idempotency-Key` (۸ تا ۲۰۰ نویسه) می‌خواهد (GR-04). تکرار با همان کلید و همان بدنه همان پاسخ را برمی‌گرداند (`Idempotent-Replayed: true`) و چیزی را دوباره اجرا نمی‌کند؛ همان کلید با بدنه دیگر = 422. کلیدها ۳۰ روز نگه داشته می‌شوند (`npm run job:purge-idempotency`).
- نوشتن با کوکی فقط از همان مبدأ پذیرفته است (CSRF)؛ با Bearer محدودیت مبدأ ندارد.
- محدودیت نرخ: `RATE_LIMIT_PER_MIN` برای هر کاربر در هر نمونه سرور (پیش‌فرض ۳۰۰؛ پاسخ 429 با `Retry-After`).
- `as_of=YYYY-MM-DD` روز تحلیل (پیش‌فرض امروز به وقت تهران یا `ANALYTICS_AS_OF`)؛ فهرست‌ها `limit` (۱ تا ۲۰۰) و `offset` دارند.
- نگاشت خطا: 401 بدون ورود، 403 نقش ناکافی، 404 یافت‌نشده، 409 وضعیت نامعتبر، 422 ورودی نامعتبر یا قاعده کسب‌وکار (مثلاً کمبود موجودی کیف پول، فوریت جعلی)، 429، 500 (بدون جزئیات؛ شناسه درخواست در لاگ).

## دسترسی کارمند در نسخه جاری

نقش زندهٔ عضو در هر درخواست بررسی می‌شود. برای کارمند عادی، از میان مسیرهای جدول زیر فقط فهرست و مشخصات پایه مشتری، رضایت و بایگانی بازاریابی، برداشت کیف پول برای فروش و فهرست سطوح وفاداری در دسترس‌اند. مسیر گفت‌وگو راهنمای کار با فروشگاه را بدون دسترسی به گزارش‌های مدیریتی برمی‌گرداند. مسیرهای دیگر برای این نقش پاسخ ۴۰۳ دارند. مجوزهای جزئی هر عملیات مانند ثبت رضایت همچنان برقرارند. حساب «فقط صندوق» از رابط صندوق استفاده می‌کند.

در جدول، «عضو» در سایر مسیرها به عضو مجاز مانند مالک یا مربی با دسترسی مربوط اشاره دارد. برای گزارش‌های مالی از حساب کارمند استفاده نکنید.

## Endpointها
| گروه | Endpoint | نقش | توضیح |
|---|---|---|---|
| Customers | `GET /customers?q=` | عضو | فهرست مشتریان |
| | `GET /customers/{id}` | عضو | پروفایل، رضایت هر کانال، موجودی کیف پول |
| | `GET /customers/{id}/rfm` | عضو | امتیازها، سگمنت و شواهد (GR-09) |
| | `GET /customers/{id}/recommendations` | عضو | پیشنهادهای هوشمند مشتری با شواهد |
| | `GET /customers/{id}/churn` | عضو | آخرین پیش‌بینی ریزش مشتری با توضیح (404 اگر ثبت نشده) |
| | `GET /customers/{id}/predictions` | عضو | آخرین پیش‌بینی هر مدل (ریزش، خرید ۳۰ روز آینده، CLV ۱۸۰ روزه) با منبع و توضیح |
| | `POST /customers/{id}/consent` `{channel, granted, evidence?}` | لغو: عضو؛ ثبت: مالک با مدرک | |
| | `POST /customers/{id}/archive-marketing` | عضو | خروج یک‌طرفه از بازاریابی |
| Analytics | `GET /analytics/rfm?segment=` · `segments` · `profitability?days=` · `forecast` · `inventory` · `market-basket?active=` · `campaign-effectiveness` · `benchmark` · `kpi?days=` · `price-sensitivity?band=` | عضو | فقط فاکتورهای معتبر (GR-08)؛ سود پس از تخفیف و کیف پول؛ `kpi` = چارچوب KPI PDF §18 با تعریف و شواهد هر شاخص |
| | `GET /analytics/churn?min_probability=` | عضو | احتمال ریزش ۹۰ روزه آخرین روز امتیازدهی (مدل یا قاعده) با سه عامل مؤثر |
| | `GET /analytics/predictions?model=churn_logreg\|next_purchase_30d\|clv_180d&min=` | عضو | مشتریان به ترتیب پیش‌بینی آخرین روز امتیازدهی؛ CLV در `predicted_value` (تومان) |
| | `GET /analytics/sales-forecast?scope=seller\|category\|product` | عضو | آخرین پیش‌بینی هفتگی با بازه ۸۰٪، آزمون روش‌ها و دلیل انتخاب، سیگنال تأمین، دقت زنده |
| | `GET /analytics/seasonality` | عضو | شاخص فصل‌های شمسی هر دسته (با تعداد دفعات دیده‌شدن) و اثر رویدادهای تقویم |
| | `GET /analytics/bundles` | عضو | قواعد با p فیشر، q (BH)، بازه Lift و پایداری؛ قواعد دسته؛ باندل‌های پیشنهادی با پله تخفیف و نقطه سربه‌سر؛ عملکرد باندل‌های فعال |
| | `GET /analytics/uplift?dimension=overall\|objective\|segment\|incentive\|channel\|churn_band\|objective_segment` | عضو | Uplift هر بخش از کمپین‌های سنجیده (آزمون − کنترل درون هر کمپین، بازه ۹۵٪، پس از هزینه پیام) و انتظار در برابر واقعیت |
| Models | `GET /models` | عضو | ثبت مدل‌ها (قهرمان اول): معیارهای اعتبارسنجی در برابر قاعده، کالیبراسیون، دلیل تصمیم؛ اجراهای اخیر با تأخیر و PSI |
| Suggestions | `GET /suggestions?status=` | عضو | |
| | `POST /suggestions/{id}/approve` `{note?}` · `reject` `{note}` | مالک | GR-07 |
| | `POST /suggestions/{id}/execute` | عضو | اجرا فقط از Job (`job:execute-suggestions`) و از دروازه‌های کمپین؛ تأییدشده = 202، وگرنه 409 |
| Campaigns | `POST /campaigns` | عضو | ساخت پیش‌نویس (فیلدهای PDF §13) → 201؛ `message_b` اختیاری: متن دوم برای آزمون A/B (همان بررسی‌های متن اول؛ در پیامک هم‌اندازه با آن) |
| | `GET /campaigns/{id}` · `GET /campaigns/{id}/results` | عضو | نتیجه افزایشی نسبت به گروه کنترل؛ با متن دوم، `variants`: مقایسه دو متن و برنده |
| | `POST /campaigns/{id}/launch` | مالک | پیش‌نویس از دروازه‌ها می‌گذرد (رضایت، GR-05، GR-06، ریسک)؛ نیاز به تأیید = 202؛ ردشده = 422؛ تأییدشده ارسال می‌شود |
| Wallet | `GET /wallet?customer_id=` · `GET /wallet/transactions?customer_id=` | عضو | |
| | `POST /wallet/credit` `{customer_id, amount, reason, expires_at?}` | مالک | کلید Idempotency همان کلید دفتر کیف پول است |
| | `POST /wallet/debit` `{customer_id, amount, reason, invoice_id?}` | عضو | هرگز بیش از موجودی یا مانده فاکتور |
| Inventory | `GET /inventory/dead-stock` · `restock-alerts` · `velocity` | عضو | با شواهد هر سیگنال |
| Loyalty | `GET /loyalty/account?customer_id=` · `GET /loyalty/tiers` | عضو | امتیاز، رده و انقضای آن، رده بعدی؛ آستانه و مزایای رده‌ها |
| | `POST /loyalty/redeem` `{customer_id, points}` | عضو | تبدیل امتیاز به اعتبار کیف پول؛ کلید Idempotency همان کلید دفتر امتیاز است |

| Bundles | `GET /bundles` | عضو | باندل‌های ثبت‌شده |
| | `POST /bundles` `{antecedent_product_id, consequent_product_id, discount_pct}` | عضو | پیشنهاد؛ جفت باید قابل پیشنهاد و تخفیف با سقف افزایش سودآور باشد (GR-06) وگرنه 422؛ جفت با پیشنهاد زنده 409 |
| | `POST /bundles/{id}/decide` `{decision: approve\|reject\|retire, note?}` | مالک | GR-07؛ رد و پایان با دلیل |
| Corrections | `GET /corrections` | عضو | پیشنهادهای خوداصلاحی و تصمیم‌ها |
| | `POST /corrections/{id}/decide` `{approve, note?}` | مالک | اعمال یا رد (با دلیل)؛ GR-07 |
| Referral | `GET /referrals?status=` | عضو | ثبت‌های رفرال با امتیاز و دلایل تقلب |
| | `POST /referrals/invite` `{customer_id}` | مالک | دعوت تأییدشده؛ واجدشرایط‌بودن (PDF §9) در SQL |
| | `POST /referrals/register` `{customer_id, referral_code}` | عضو | هنگام ثبت‌نام؛ امتیاز تقلب؛ هدیه خرید اول معرفی‌شده |
| | `POST /referrals/{id}/approve-reward` `{approve?, note?}` | مالک | بازبینی دستی معرفی مشکوک |

| Competitors | `GET\|POST /competitors/tracked-products` `{product_id, competitor_name, source?, source_url?, competitor_product_identifier?}` | عضو | ردیابی پیشنهاد رقیب؛ لینک فقط https بدون اطلاعات ورود |
| | `POST /competitors/{id}/prices` `{price, availability?, observed_at?, origin?: manual\|csv}` | عضو | ثبت قیمت دیده‌شده؛ کلید Idempotency همان کلید مشاهده است |
| | `GET /competitors/alerts?all=` | عضو | هشدار رقیب ارزان‌تر، تغییر معنادار یا قیمت قدیمی با پیشنهاد سودمحور؛ هرگز تغییر خودکار قیمت |
| | `POST /competitors/{id}/check` | عضو | بررسی خودکار در صف؛ تا اتصال منبع (با تأییدیه قانونی مالک) روشن نباشد 409 |
| | `POST /competitors/crawler/disable` | عضو | Kill Switch: همه اتصال‌های بیرونی خاموش و صف متوقف |
| | `GET\|POST /competitors/connectors` `{source, adapter, config, refresh_hours?, enabled?, legal_attestation?}` | دریافت: عضو؛ ثبت: مالک | تنظیم اتصال API (بدون کلید؛ نام متغیر محیطی در `auth.secret_env`)؛ تغییر تنظیمات اتصال را خاموش می‌کند؛ راهنما: `docs/competitor-connectors.md` |

Ghost Shopper و آداپتور شبکه‌ای منابع بیرونی تا بررسی قانونی پیاده نشده‌اند.

## آزمون
`npm run test:api` اپ ساخته‌شده را با `next start` بالا می‌آورد و همه گروه‌ها را روی HTTP واقعی می‌آزماید (توکن‌ها با یک `JWT_SECRET` تصادفی همان اجرا امضا می‌شوند). فقط روی پایگاه داده آزمایشی اجرا شود (CI)؛ نوشتن‌ها ثبت می‌شوند.
