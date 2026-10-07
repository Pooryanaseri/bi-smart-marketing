# اتصال API قیمت رقبا (فاز ۵، `0038`–`0039`)

این راهنما برای روزی است که API رسمی یا مجوز یک منبع قیمت (مثلاً یک Aggregator مجاز) گرفته شد. اتصال **فقط با تنظیمات** انجام می‌شود؛ کد تازه لازم نیست.

## پیش از هر کار: بررسی قانونی (PDF §17)
- اولویت با API رسمی؛ قوانین استفاده (ToS) و محدودیت درخواست منبع رعایت شود.
- هیچ دور زدن احراز هویت، کپچا یا محدودیت.
- فقط فیلدهای لازم ذخیره می‌شود: قیمت، موجودی، زمان.
- نتیجه بررسی به‌صورت «تأییدیه قانونی» مکتوب هنگام روشن کردن اتصال ثبت می‌شود (در ثبت ممیزی).

## گام‌ها
1. **کلید API در محیط Worker** (هرگز در پایگاه داده، کد، لاگ یا گیت):
   `COMPETITOR_SHOP_KEY=...` در Secrets محیط اجرای Job.
   **و اتصال کلید به فروشنده و میزبان، توسط اپراتور پلتفرم** (نه مالک فروشگاه):
   `COMPETITOR_SECRET_BINDINGS={"COMPETITOR_SHOP_KEY": {"sellers": ["<seller uuid>"], "hosts": ["api.shop.ir"]}}`
   Worker کلید را فقط برای همین فروشنده و فقط به همین میزبان می‌فرستد؛ اگر فروشنده‌ای دیگر نام همین متغیر را
   در تنظیمات بنویسد، یا میزبان دیگری بدهد، درخواستی ارسال نمی‌شود («not bound»). نشانی IP، `localhost` و
   هر نامی که به نشانی داخلی/خصوصی resolve شود (هنگام اتصال، پس از DNS) رد می‌شود؛ سقف حجم پاسخ هنگام دریافت اعمال می‌شود.
2. **تنظیمات اتصال** (مالک؛ صفحه `/competitors` یا `POST /api/v1/competitors/connectors`):
   ```json
   {
     "url_template": "https://api.example.ir/v1/products/{identifier}/price",
     "auth": { "type": "header", "name": "X-Api-Key", "secret_env": "COMPETITOR_SHOP_KEY" },
     "price_path": "data.offers[0].price",
     "availability_path": "data.offers[0].stock",
     "in_stock_values": ["available", "موجود"],
     "out_of_stock_values": ["unavailable", "ناموجود"],
     "currency": "IRR",
     "timeout_ms": 8000,
     "max_response_kb": 256
   }
   ```
   | کلید | معنا |
   |---|---|
   | `url_template` | فقط `https://`، بدون نام کاربری و رمز؛ `{identifier}` (شناسه کالا نزد منبع) یا `{url}` (لینک ثبت‌شده) که کدگذاری می‌شود و نمی‌تواند میزبان یا مسیر را عوض کند |
   | `auth.type` | `none`، `header` (با `name`)، `query` (با `name`)، `bearer` |
   | `auth.secret_env` | **نام** متغیر محیطی کلید، با پیشوند `COMPETITOR_`؛ خود کلید هرگز |
   | `price_path` / `availability_path` | مسیر نقطه‌ای در پاسخ JSON، مثل `data.offers[0].price` |
   | `currency` | `IRT` (تومان) یا `IRR` (ریال؛ ÷ ۱۰) |
   | `timeout_ms` / `max_response_kb` | ۱۰۰۰ تا ۱۵۰۰۰ میلی‌ثانیه / ۱ تا ۱۰۲۴ کیلوبایت |

   کلید ناشناخته (مثلاً `api_key`) رد می‌شود تا کلید اشتباهاً در پایگاه داده نرود. فاصله بررسی (`refresh_hours`، ۱ تا ۱۶۸) هم همین‌جا.
3. **آزمایش یک درخواست** (بدون نوشتن در پایگاه داده):
   ```bash
   COMPETITOR_SHOP_KEY=... COMPETITOR_SECRET_BINDINGS='{"COMPETITOR_SHOP_KEY":{"sellers":["<seller uuid>"],"hosts":["api.shop.ir"]}}' \
     npm run competitor:test-connector -- --config=connector.json --seller=<seller uuid> --identifier=12345 --confirm
   ```
4. **ثبت کالاهای رقیب** با منبع همین اتصال و شناسه کالا نزد منبع (`competitor_product_identifier`) یا لینک.
5. **روشن کردن** با تأییدیه قانونی مکتوب (مالک). هر تغییر بعدی تنظیمات اتصال را خاموش می‌کند تا دوباره تأیید شود.
6. **روشن کردن Worker**: `COMPETITOR_CRAWLER_ENABLED=true` و زمان‌بندی `npm run job:competitor-checks` (مثلاً هر ساعت). Worker هر بار کالاهایی را که بررسی‌شان از `refresh_hours` قدیمی‌تر است در صف می‌گذارد و بررسی می‌کند.

## حفاظ‌ها
- **Kill Switch سه‌لایه:** env `COMPETITOR_CRAWLER_ENABLED`؛ دکمه «خاموش کردن همه» / `POST /competitors/crawler/disable` (هر عضو)؛ خاموش کردن هر اتصال (مالک).
- **محدودیت درخواست** هر منبع در دقیقه (`rate_limit_per_minute`)، مشترک بین همه نمونه‌های Worker (در SQL).
- **تلاش دوباره** با تأخیر ۲، ۴، ۸، ۱۶ دقیقه (حداکثر ۵ بار)؛ پاسخ 429 هم خطا حساب می‌شود.
- **Circuit Breaker:** ۵ خطای پیاپی یک منبع = ۳۰ دقیقه توقف آن منبع.
- **فقط میزبان تنظیم‌شده، فقط https، بدون دنبال کردن redirect، سقف زمان و حجم پاسخ، فقط JSON.**
- **قیمت شما هرگز خودکار تغییر نمی‌کند**؛ هشدارها پیشنهاد سودمحور می‌دهند و تصمیم با مالک است.
- Ghost Shopper پیاده نشده است.
