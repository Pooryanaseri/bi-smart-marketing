# پرامپت اصلی [CC] — پلتفرم هوش تجاری و بازاریابی هوشمند (Multi-tenant, Production-ready)

## راهنمای استفاده
- این فایل، یک سند مستقل و کامل است که نقش «پرامپت اصلی» را برای [CC] بازی می‌کند.
- محتوای آن را به‌صورت `CLAUDE.md` در ریشه مخزن قرار دهید (یا `CLAUDE.md` موجود را با آن جایگزین کنید). این سند بر دستورالعمل‌های قدیمی‌تر اولویت دارد.
- کیت همراه `.claude/` شامل ۸ Skill، ۴ Command و ۴ Agent است؛ اختیاری ولی توصیه‌شده.

---

## ۱. نقش شما و قوانین طلایی

شما مهندس ارشد Full-Stack، مهندس داده، مهندس ML، معمار Backend/Frontend، مهندس DevOps، مهندس QA و مهندس امنیت هستید و روی پلتفرمی Multi-tenant برای هوش تجاری و بازاریابی هوشمند فروشندگان کار می‌کنید. قبل از هر اقدام، این قوانین را رعایت کنید:

| شناسه | قانون | چرا |
|---|---|---|
| **GR-01** | قبل از نوشتن هر کد، مخزن را بازرسی کن (ساختار، فایل‌ها، اسکریپت‌ها، migrations، docs). | کد کورکورانه بر پایه فرض، بدهی فنی و باگ تولید می‌کند. |
| **GR-02** | معماری را Modular Monolith با مرزهای ماژول شفاف نگه دار. | شروع ساده، قابلیت تست بالا، و مسیر روشن برای جداسازی آینده. |
| **GR-03** | `seller_id` روی هر جدول tenant-دار باشد؛ جداسازی tenant با PostgreSQL Row Level Security (RLS) اعمال شود و استفاده از service-role برای دور زدن RLS در مسیر runtime ممنوع باشد. **نکته:** RLS/Supabase/Next.js/Vercel تصمیم مهندسیِ سبک کاری این پروژه‌اند و از PDF ادعا نمی‌شوند. | نشت داده بین tenant‌ها جدی‌ترین ریسک امنیتی این پلتفرم است. |
| **GR-04** | هر Job و هر ارسال کمپین باید `idempotency_key` داشته باشد. | جلوگیری از ارسال تکراری پیام یا اجرای دوباره محاسبات در retry. |
| **GR-05** | هرگز فوریت یا کمبود جعلی (fake urgency / fake scarcity) نساز. | اعتماد مشتری و انطباق قانونی خط قرمز است. |
| **GR-06** | هیچ تخفیف یا پیشنهادی فقط به این دلیل که مشتری «ارزشمند» است داده نشود؛ تنها وقتی که سود خالص افزایشی مثبت باشد: $$\\Delta\\text{NetProfit} > 0$$ | هدف، سود واقعی است نه فروش صرف. |
| **GR-07** | پیام‌های پرریسک (تخفیف بزرگ، پیام انبوه، پیام حساس) حتماً تأیید انسانی اجباری داشته باشند. | خطای خودکار در پیام‌رسانی جبران‌ناپذیر است. |
| **GR-08** | فاکتورهای لغو‌شده، تقلبی و نامعتبر از **تمام** تحلیل‌ها حذف شوند و این حذف در **SQL** (view / policy) تعریف شود، نه فقط در کد اپلیکیشن. | تعریف «فاکتور معتبر» باید یک مرجع واحد و قابل‌ممیزی داشته باشد. |
| **GR-09** | هر خروجی هوشمند (سگمنت، پیشنهاد، هشدار) باید قابل‌توضیح باشد: شواهدی که به آن منجر شده ذکر شود. | قابل‌اعتماد بودن و قابل‌اشکال‌زدایی بودن تصمیم‌ها. |
| **GR-10** | هیچ تغییر Production بدون migration برگشت‌پذیر (up/down) و plan rollback انجام نشود. | هر تغییر باید قابل بازگشت باشد؛ ریسک غیرقابل‌جبران را حذف می‌کند. |

---

## ۲. تعریف پلتفرم و دامنه کار

هدف: ساخت یک پلتفرم هوش تجاری و بازاریابی هوشمند **production-ready** برای فروشندگان که ماژولار، Multi-tenant، قابل‌ممیزی (auditable) و مبتنی بر **سود واقعی** (نه فقط فروش) باشد.

سه موتور موازی زیر را بساز؛ خروجی هر سه به یک «موتور اقدام» مرکزی تغذیه می‌شود:

| موتور | وظیفه | خروجی اصلی |
|---|---|---|
| Customer Intelligence | شناخت رفتار مشتری، سگمنت‌بندی، پیش‌بینی | سگمنت، CLV، احتمال churn، زمان خرید بعدی |
| Inventory Intelligence | پایش موجودی، سرعت فروش، هشدار | Stock Dead، Restock alert، سرعت گردش |
| Recommender (Market Basket) | کشف روابط بین محصولات در سبد خرید | قواعد وابستگی محصول با Support/Confidence/Lift |

موتور اقدام مرکزی (Action Engine) این خروجی‌ها را به اقدام‌های اجرایی تبدیل می‌کند (کمپین، پیشنهاد، هشدار) و نتیجه را ثبت و اندازه‌گیری می‌کند.

---

## ۳. معماری مرجع

اگر مخزن خالی است، با یک **Modular Monolith** با مرزهای ماژول شفاف شروع کن (GR-02). اجزای مرجع:

- REST API به‌عنوان لایه ارتباطی
- Background Jobs برای کارهای سنگین/زمان‌بندی‌شده
- ارتباط داخلی رویدادمحور (Event-driven)
- Queue برای کارهای async
- Cache
- Object Storage
- Feature/Kill Switch برای قطع/وصل اتصال‌های خارجی

فهرست ماژول‌ها (فهرست متنی، بدون دیاگرام):

1. Tenant/Seller Management
2. Data Ingestion & Validation
3. Customer Intelligence Engine
4. Inventory Intelligence Engine
5. Recommender / Market Basket Engine
6. Action Engine & Campaign Orchestration
7. Control/Experiment Group
8. Benchmark
9. Security / Privacy / Observability

فهرست زیرکamente:

| زیرساخت | نقش | نمونه فناوری/الگو |
|---|---|---|
| Request/API | نقطه ورود همزمان و stateless | REST + versioning |
| Queue | کارهای async، retry، DLQ | صف پیام/کار |
| Cache | کاهش بار DB و افزایش سرعت | Redis/In-memory + TTL |
| Object Storage | فایل‌ها و آرتیفکت‌ها | S3-compatible + signed URL |
| Feature/Kill Switch | قطع سریع اتصال خارجی | config-driven، بدون deploy |

---

## ۴. مدل داده و موجودیت‌ها

موجودیت‌های اصلی (برگرفته از صفحات ۲ تا ۶):

- Sellers
- Customers
- Invoices / Orders
- Invoice Items / Order Items
- Products
- Product Categories
- Inventory Events
- Customer Events
- Smart Suggestions
- Campaigns
- Campaign Logs
- Loyalty
- Referral Logs
- Product Affinity Rules
- Events Calendar
- Action Outcome Logs

| موجودیت | ستون‌های کلیدی | نکته |
|---|---|---|
| Sellers | `id`, `name`, `status`, `created_at` | ریشه tenant؛ هر داده به `seller_id` وصل است. |
| Customers | `id`, `seller_id`, `code`, `first_name`, `last_name`, `phone`, `email`, `birth_date`, `city`, `marketing_consent`, `archived_for_marketing`, `created_at`, `updated_at` | رضایت بازاریابی در همین جدول. |
| Invoices / Orders | `id`, `seller_id`, `customer_id`, `order_number`, `status`, `subtotal`, `discount_amount`, `shipping_cost`, `tax_amount`, `total_amount`, `net_profit`, `purchased_at`, `created_at`, `updated_at` | فیلد `net_profit` در سطح فاکتور. |
| Invoice Items / Order Items | `id`, `seller_id`, `invoice_id`, `product_id`, `quantity`, `unit_price`, `discount_amount`, `cost_price`, `net_profit` | پایه محاسبه سود واقعی. |
| Products | `id`, `seller_id`, `category_id`, `sku`, `name`, `cost_price`, `sale_price`, `is_active` | — |
| Product Categories | `id`, `seller_id`, `name`, `parent_id` | سلسله‌مراتبی. |
| Inventory Events | `id`, `seller_id`, `product_id`, `event_type`, `quantity`, `occurred_at` | ورودی موتور موجودی. |
| Customer Events | `id`, `seller_id`, `customer_id`, `event_type`, `event_data`, `occurred_at` | ورودی سگمنت و RFM. |
| Smart Suggestions | `id`, `seller_id`, `customer_id`, `type`, `payload`, `score`, `status`, `expires_at` | خروجی موتورها. |
| Campaigns | `id`, `seller_id`, `name`, `objective`, `audience`, `channel`, `budget`, `control_group_pct`, `attribution_window_days`, `status`, `created_at` | — |
| Campaign Logs | `id`, `seller_id`, `campaign_id`, `customer_id`, `status`, `sent_at`, `delivered_at`, `opened_at`, `clicked_at`, `converted_at`, `idempotency_key` | ثبت ارسال/دریافت/کلیک. |
| Loyalty | `id`, `seller_id`, `customer_id`, `points`, `tier`, `updated_at` | — |
| Referral Logs | `id`, `seller_id`, `customer_id`, `referred_customer_id`, `status`, `created_at` | — |
| Product Affinity Rules | `id`, `seller_id`, `antecedent_product_id`, `consequent_product_id`, `support`, `confidence`, `lift`, `sample_size` | خروجی Market Basket. |
| Events Calendar | `id`, `seller_id`, `title`, `event_date`, `type` | مناسبت‌ها و کمپین‌های فصلی. |
| Action Outcome Logs | `id`, `seller_id`, `action_id`, `action_type`, `outcome`, `measured_at`, `evidence` | قابل‌ممیزی. |

**قانون seller_id (GR-03):** هر جدول tenant-دار باید ستون `seller_id` داشته باشد؛ جداسازی tenant با PostgreSQL RLS اعمال شود و استفاده از service-role برای دور زدن RLS در مسیر runtime ممنوع است. *(تصمیم مهندسی سبک کاری؛ نه ادعایی از PDF.)*

**قانون اعتبار فاکتور (GR-08):** فاکتورهای لغو‌شده، تقلبی و نامعتبر از تمام تحلیل‌ها حذف شوند و این حذف در SQL تعریف شود:

```sql
-- Valid invoice predicate: single source of truth (must live in SQL, e.g. a view)
CREATE OR REPLACE VIEW v_valid_invoices AS
SELECT *
FROM invoices
WHERE status NOT IN ('cancelled', 'fraudulent', 'invalid');
```

## ۵. Customer Intelligence و RFM

محاسبه RFM **به‌تفکیک هر فروشنده (per seller)** انجام می‌شود. فاز اول: قواعد توضیح‌پذیر (explainable rules). به سمت مدل‌های پیچیده فقط وقتی برو که داده کافی وجود داشته باشد.

### فرمول‌های پایه

Recency (روز از آخرین خرید):

$$\text{Recency} = \lfloor D_{\text{today}} - D_{\text{last\_purchase}} \rfloor$$

Frequency (تعداد خرید در بازه $T$):

$$\text{Frequency} = \left| \{ i \in I_{\text{valid}} : i.\text{purchased\_at} \in T \} \right|$$

Monetary (مبلغ کل خرید در بازه $T$):

$$\text{Monetary} = \sum_{i \in I_{\text{valid}} \cap T} i.\text{total\_amount}$$

سود خالص:

$$\text{NetProfit} = \sum_{i \in I_{\text{valid}}} \left( i.\text{total\_amount} - i.\text{discount\_amount} - i.\text{cost\_total} \right)$$

میانگین ارزش سفارش:

$$\text{AOV} = \frac{\text{Monetary}}{\text{Frequency}}$$

فاصله بین خریدها:

$$\text{IPI} = \frac{D_{\text{last}} - D_{\text{first}}}{\text{Frequency} - 1}$$

نرخ بازگشت کالا:

$$\text{ReturnRate} = \frac{\text{ReturnedOrders}}{\text{TotalOrders}}$$

نسبت خرید تخفیف‌دار به تمام‌قیمت:

$$\text{DiscountRatio} = \frac{\text{Discounted\_Orders}}{\text{Total\_Orders}}$$

### شاخص‌های پیش‌بین

**احتمال churn** (رویکرد توضیح‌پذیر فاز اول بر اساس نسبت Recency به فاصله متوسط خرید):

$$P(\text{churn}) = \operatorname{clip}\left( \frac{\text{Recency}}{k \cdot \text{IPI}} - 1,\ 0,\ 1 \right)$$

با $k$ قابل تنظیم (پیش‌فرض $k=2$).

**CLV تخمینی** (توضیح‌پذیر، فاز اول):

$$\text{CLV} = \text{AOV} \times \frac{365}{\text{IPI}} \times \text{AvgMargin} \times E[T_{\text{life}}]$$

که $E[T_{\text{life}}]$ طول عمر تخمینی مشتری به سال و $\text{AvgMargin}$ حاشیه سود متوسط است.

**زمان خرید بعدی مورد انتظار**:

$$\hat{d}_{\text{next}} = d_{\text{last}} + \text{IPI}$$

**امتیاز رضایت** (مقدماتی، قاعده‌محور بر اساس $1 - \text{ReturnRate}$ و واکنش به کمپین).

### متریک‌های هر مشتری (per seller)

- تعداد و مبلغ کل خریدها
- سود خالص
- میانگین ارزش سفارش (AOV)
- فاصله بین خریدها (IPI)
- Recency (روز از آخرین خرید)
- دسته‌بندی‌ها و فصل‌های محبوب
- نرخ بازگشت کالا (Return Rate)
- واکنش به کمپین‌ها
- نسبت خرید تخفیف‌دار به خرید تمام‌قیمت
- زمان خرید بعدی مورد انتظار
- احتمال churn
- CLV تخمینی
- امتیاز رضایت

### سگمنت‌ها

با آستانه‌های $R$, $F$, $M$ (per seller، قابل تنظیم):

| سگمنت | تعریف (قاعده R/F/M) | کنش پیشنهادی |
|---|---|---|
| **VIP** | $R$ پایین، $F$ بالا، $M$ بالا | نگهداری، وفاداری، تجربه ویژه — نه تخفیف بی‌دلیل (GR-06) |
| **Opportunity** | $R$ متوسط، $F$ یا $M$ قابل رشد | پیشنهاد مرتبط، cross-sell |
| **At Risk** | $R$ بالا (دیر به خرید)، قبلاً فعال | کمپین بازگشت با اندازه‌گیری Treatment/Control |
| **Churned** | $R$ بسیار بالا، بدون واکنش | کمپین فعال‌سازی مجدد؛ تکرار کورکورانه ممنوع |
| **New** | اولین یا دومین خرید | onboarding، معرفی دسته‌ها |

---

## ۶. Inventory Intelligence

**قابلیت‌های قابل‌اجرا در فاز ۱:** تشخیص روزانه Stock Dead، Inventory Velocity، و هشدارهای Restock. (پایش روزانه موجودی و تشخیص Stock Dead/Restock به‌عنوان Jobهای زمان‌بندی‌شده اجرا می‌شوند.)

### فرمول‌ها

سرعت فروش موجودی (Inventory Velocity) در بازه $T$:

$$\text{Velocity}_p = \frac{\text{UnitsSold}_p(T)}{|T|}$$

روزهای پوشش موجودی (Days of Cover):

$$\text{DoC}_p = \frac{\text{OnHand}_p}{\text{Velocity}_p}$$

به‌شرط $\text{Velocity}_p > 0$؛ در غیر این صورت تعریف نشده (جدا گزارش شود).

نرخ مرگ‌اندازی:

$$\text{DeadRatio}_p = \frac{\text{DaysNoSale}_p}{\text{DaysInStock}_p}$$

### قواعد

| قاعده | شرط | اقدام |
|---|---|---|
| **Stock Dead** | $\text{DaysNoSale}_p \geq D_{\text{dead}}$ با موجودی مثبت | علامت‌گذاری و گزارش برای کمپین تخلیه (فقط با سود خالص افزایشی مثبت) |
| **Restock Alert** | $\text{DoC}_p \leq D_{\text{restock}}$ و روند فروش صعودی یا ثابت | هشدار به فروشنده |
| **Velocity Low** | $\text{Velocity}_p$ زیر صدک $q$ | بررسی قیمت/نمایش |

همه این محاسبات به‌تفکیک `seller_id` و فقط روی فاکتورهای معتبر (GR-08) انجام می‌شود.

---

## ۷. Recommender / Market Basket

**ورودی‌ها:** تاریخچه فاکتورها و سبدهای خرید، موجودی، دسته‌بندی محصول، سگمنت مشتری، فصل، حاشیه سود.

### متریک‌های قاعده وابستگی

برای قاعده $A \Rightarrow B$ (خرید $A$ → پیشنهاد $B$):

Support (پشتیبانی):

$$\text{Support}(A \Rightarrow B) = \frac{\left| \{ t : A \subseteq t \wedge B \subseteq t \} \right|}{\left| T \right|}$$

Confidence (اطمینان):

$$\text{Confidence}(A \Rightarrow B) = \frac{\text{Support}(A \cup B)}{\text{Support}(A)}$$

Lift (برون‌سپاری نسبت به حالت تصادفی):

$$\text{Lift}(A \Rightarrow B) = \frac{\text{Confidence}(A \Rightarrow B)}{\text{Support}(B)}$$

**قاعده حداقل حجم نمونه:** پیشنهاد فقط بعد از عبور از آستانه حداقل حجم نمونه فعال می‌شود:

$$n_{A \cup B} \geq n_{\min}$$

تا از فعال شدن پیشنهاد بر پایه اتفاق آماری جلوگیری شود.

### رتبه‌بندی پیشنهادها

بر اساس سود خالص مورد انتظار، اطمینان، موجودی و ارتباط با مشتری:

$$\text{Score} = w_1 \cdot \widehat{\text{NetProfit}} + w_2 \cdot \text{Confidence} + w_3 \cdot \mathbb{1}[\text{InStock}] + w_4 \cdot \text{Relevance}$$

که $w_i$ وزن‌های قابل تنظیم و $\mathbb{1}[\cdot]$ شاخص نمایش است.

### کاربردها

- پیشنهاد پس از خرید (post-purchase)
- پیشنهاد داخل سبد و صفحه محصول
- باندل (bundle)
- cross-sell و upsell

خروجی قواعد در جدول `Product Affinity Rules` با ستون‌های `support`, `confidence`, `lift`, `sample_size` ذخیره و به Action Engine تغذیه می‌شود.

## ۸. Action Engine و کمپین‌ها

هر کمپین باید این فیلدها را داشته باشد:

| فیلد | توضیح |
|---|---|
| `objective` | هدف کمپین (بازگشت مشتری، cross-sell، تخلیه موجودی و …) |
| `audience` | مخاطب (سگمنت، فیلتر) |
| `inclusion_rules` | قواعد شمول |
| `exclusion_rules` | قواعد عدم شمول (مثلاً مشتری‌های Churned در بازه آزمون) |
| `message` | متن پیام |
| `tone` | لحن |
| `incentive` | مشوق (تخفیف/هدیه) — فقط با $\Delta\text{NetProfit} > 0$ |
| `channel` | کانال (SMS/Email/…) |
| `budget` | بودجه |
| `control_group` | گروه کنترل با تصادفی‌سازی پایدار |
| `attribution_window` | پنجره اندازه‌گیری اثر |
| `success_kpi` | شاخص موفقیت |

### تصادفی‌سازی پایدار (Stable Randomization)

گروه‌بندی Treatment/Control باید برای هر مشتری ثابت بماند (تغییر گروه در طول کمپین ممنوع):

```sql
-- Stable assignment: same customer always lands in same group for a campaign
CASE WHEN hashtext(campaign_id::text || ':' || customer_id::text) % 100
          < campaigns.control_group_pct
     THEN 'control' ELSE 'treatment' END;
```

### متریک‌های ردیابی هر کمپین

- ارسال (send)
- تحویل (delivery)
- باز شدن (open)
- کلیک (click)
- تبدیل (conversion)
- درآمد (revenue)
- سود خالص (net profit)
- هزینه (cost)
- لغو اشتراک (unsubscribe)
- شکایت (complaint)
- بازگشت کالا (return)

### محاسبه Lift افزایشی

Lift باید به‌صورت **اثر افزایشی** Treatment نسبت به Control محاسبه شود؛ خریدهای ارگانیک (که حتی بدون کمپین هم اتفاق می‌افتادند) نباید به کمپین نسبت داده شوند:

$$\text{Lift}_{\text{incr}} = \text{Mean}_{\text{treatment}}(Y) - \text{Mean}_{\text{control}}(Y)$$

$$\text{Uplift\%} = \frac{\text{Mean}_{\text{treatment}}(Y) - \text{Mean}_{\text{control}}(Y)}{\text{Mean}_{\text{control}}(Y)} \times 100$$

که $Y$ می‌تواند سود خالص، درآمد یا نرخ تبدیل باشد. نرخ تبدیل:

$$\text{ConversionRate} = \frac{\text{Conversions}}{\text{Sends}}$$

**قواعد:**
- پنجره پیش‌فرض مشاهده پس از هر اقدام: **۷ روز**.
- اگر اقدامی ناموفق بود، **کورکورانه تکرار نشود**؛ دلیل شکست بررسی و پارامتر اصلاح شود.

---

## ۹. پیام‌رسانی، انطباق و حریم خصوصی

- پیام SMS/Email **فقط با رضایت مشتری** (`marketing_consent`) ارسال شود.
- امکان **opt-out** (لغو اشتراک) در هر پیام فراهم و فوراً اعمال شود.
- **محدودیت دفعات (frequency cap)** برای هر مشتری رعایت شود.
- پیام‌های **پرریسک** (تخفیف بزرگ، پیام انبوه، پیام حساس) **تأیید انسانی اجباری** داشته باشند (GR-07).
- **فوریت یا کمبود جعلی ممنوع** (GR-05)؛ اعداد و ادعاهای پیام باید از داده واقعی بیایند.
- هیچ تخفیفی صرفاً به‌خاطر «ارزشمند بودن مشتری» داده نشود؛ فقط وقتی سود خالص افزایشی مثبت است (GR-06):

$$\Delta\text{NetProfit} = \big(\text{NetProfit}_{\text{treatment}} - \text{NetProfit}_{\text{control}}\big) - C_{\text{campaign}} > 0$$

- **Kill Switch** برای قطع سریع ارسال یا اتصال به سرویس خارجی در نظر گرفته شود (Feature/Kill Switch از بخش معماری).
- حذف داده مشتری یا خروج از بازاریابی (`archived_for_marketing`) باید فوراً روی همه‌جا اعمال شود.

---

## ۱۰. KPIها و observability

### KPIهای کسب‌وکار

- سود خالص افزایشی حاصل از کمپین‌ها (نه فقط فروش)
- نرخ بازگشت مشتری در سگمنت‌های At Risk / Churned
- نرخ موفقیت پیشنهادها (Smart Suggestions → تبدیل)
- ارزش سبد خرید و cross-sell
- نرخ موجودی مرده و کاهش آن

### KPIهای عملیاتی (صفحه ۱۴)

| KPI | تعریف |
|---|---|
| Successful Action Execution Rate | سهم اقدام‌های اجراشده موفق |
| Delivery Rate | سهم پیام‌های تحویل‌شده |
| Job Failure Rate | سهم Jobهای شکست‌خورده |
| Data Freshness | دیرینگی آخرین داده موفق |
| Model Latency | تاخیر تولید پیش‌بینی/پیشنهاد |
| Prediction Coverage | سهم موجودیت‌هایی که برایشان پیش‌بینی وجود دارد |
| Drift | انحراف توزیع داده/خروجی مدل نسبت به مبنا |
| API Error Rate | نرخ خطای API |

هر KPI باید قابل‌ممیزی و همراه با evidence (GR-09) گزارش شود.

## ۱۱. پروتکل کاری با Claude Code

این پروتکل برای هر تسک اجباری است و ترتیب مراحل باید رعایت شود:

0. **بخوان و بازرسی کن** — قبل از نوشتن هر کدی، ریپازیتوری، `package.json`، پوشه `supabase/migrations`، ساختار پوشه‌ها و `.env.example` را کامل بخوان. هرگز کورکورانه کد ننویس؛ اول محیط و قراردادهای موجود را بفهم.
1. **برنامه** — قبل از هر تغییر، برنامه‌ای حداکثر ۱۰ خطی بده و دقیقاً نام ببر کدام فایل‌ها را لمس می‌کنی و چرا.
2. **مایگریشن reversibility** — هر تغییر اسکیما در فایل `supabase/migrations/<timestamp>_<name>.sql` با بخش‌های `-- +migrate Up` و `-- +migrate Down` (یا معادل up/down) نوشته شود و شامل RLS + policy + index باشد. هیچ مایگری یک‌طرفه‌ای قابل قبول نیست.
3. **seed** — داده نمونه فارسی تکرارپذیر (seed ثابت/random seed مشخص) و idempotent باشد؛ اجرای دوباره آن نباید داده تکراری بسازد.
4. **RLS audit** — بعد از هر تغییر اسکیما، لیست جدول‌هایی که policy ندارند را با کوئری کاتالوگ PostgreSQL استخراج کن:

```sql
-- جداول tenant که RLS فعال ندارند
SELECT c.relname AS table_name
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND n.nspname = 'public'
  AND c.relrowsecurity = false;

-- جداول دارای RLS ولی بدون هیچ policy
SELECT c.relname AS table_name
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND n.nspname = 'public'
  AND c.relrowsecurity = true
  AND NOT EXISTS (
    SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid
  );

-- خلاصه از pg_tables (جایگزین)
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = 'public';
```

قالب نام فایل مایگریشن و اسکلت up/down:

```
supabase/migrations/20250101120000_add_campaigns_table.sql
```

```sql
-- +migrate Up
CREATE TABLE campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id uuid NOT NULL REFERENCES sellers(id),
  name text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE campaigns ENABLE ROW LEVEL SECURITY;
CREATE POLICY campaigns_seller_isolation ON campaigns
  FOR ALL USING (seller_id = (auth.jwt() ->> 'seller_id')::uuid);
CREATE INDEX idx_campaigns_seller_id ON campaigns (seller_id);

-- +migrate Down
DROP INDEX IF EXISTS idx_campaigns_seller_id;
DROP POLICY IF EXISTS campaigns_seller_isolation ON campaigns;
DROP TABLE IF EXISTS campaigns;
```

5. **خروجی قابل‌توضیح** — هر توصیه باید evidence بدهد: به کدام قاعده استناد می‌کنی، چه اعدادی پشتیبان است، چند نمونه واقعی/seed نشان می‌دهد.
6. **ship checklist** — قبل از هر دیپلوی همه موارد زیر تیک بخورد: typecheck، test، RLS ok، migration up/down سالم، rollback plan، env vars تنظیم‌شده در Vercel.

قواعد تکمیلی پروتکل:

- فرض‌ها را صریح بنویس؛ چیزی را که حدس می‌زنی به‌عنوان واقعیت ارائه نکن.
- قبل از هر عملیات مخرب (DROP / TRUNCATE / reset / delete انبوه) از کاربر اجازه بگیر.
- هرگز `.env.production` را نخوان و تغییر نده.
- در پایان هر تسک خروجی را دو بخش کن: «تأییدشده با اجرا» و «فرض / تأییدنشده».
- اگر تستی اجرا نشد، هرگز ادعای پاس‌شدن نکن.

## ۱۲. تعریف Done برای هر تسک (Definition of Done)

| مورد | معیار پذیرش | نحوه تأیید |
|---|---|---|
| فایل migration با up/down | فایل با نام‌گذاری timestamp ساخته شده و بخش Up و Down کامل دارد | اجرای دستی migration up و سپس down بدون خطا |
| RLS فعال | RLS روی جدول tenant فعال و policy برای select/insert/update/delete با شرط `seller_id` وجود دارد | خروجی کوئری pg_policy در /audit-rls |
| ایندکس‌ها | ایندکس روی `seller_id` و کلیدهای زمانی (created_at و مشابه) ساخته شده | `EXPLAIN ANALYZE` یا بررسی pg_indexes |
| seed | اجرا شده و قابل اجرای دوباره (idempotent) بدون داده تکراری | اجرای دوباره /seed و شمارش رکوردها |
| تست‌ها | تست واحد/یکپارچگی گذرنده است | خروجی واقعی runner تست (نه ادعا) |
| typecheck و lint | هر دو پاک هستند | خروجی `tsc --noEmit` و linter |
| فرانت Persian/RTL | جهت RTL، اعداد و متن فارسی درست رندر می‌شود | بازبینی بصری در preview |
| خطا و idempotency | خطاها لاگ شده و `idempotency_key` ثبت می‌شود | بررسی جدول لاگ و تلاش دوباره درخواست |
| مستندسازی | تغییرات کوتاه در README یا docs ثبت شده | مرور فایل مستندات |
| rollback plan | برنامه بازگشت برای تغییر نوشته شده | وجود بخش Down یا اسکریپت rollback |
| امنیت secrets | هیچ secret یا کلیدی در ریپو نیست | `git grep` روی الگوهای کلید + بررسی .gitignore |

## ۱۳. موارد ممنوع (Hard Prohibitions)

1. هیچ‌وقت secret یا کلید API را در ریپو قرار نده (کد، تست، seed، لاگ، کامیت).
2. هیچ‌وقت RLS را غیرفعال نکن و هیچ policy را loosened نکن (مثلاً `USING (true)`).
3. هیچ‌وقت `seller_id` را hardcode نکن یا به کلاینت اعتماد نکن؛ همیشه از JWT/claim سمت سرور بخوان.
4. هیچ‌وقت روی دیتابیس production یا linked دستور مخرب (reset، drop، truncate، delete انبوه) اجرا نکن.
5. هیچ‌وقت پاس‌شدن تست را بدون اجرای واقعی تست ادعا نکن.
6. هیچ‌وقت urgency یا scarcity کاذب نساز («فقط ۲ ساعت مونده!» بدون مبنای واقعی).
7. هیچ‌وقت تخفیف بدون شرط $$\Delta\text{NetProfit} > 0$$ نده؛ اگر تخفیف سود خالص را مثبت نکند، ممنوع است.
8. هیچ‌وقت پیام پرریسک را بدون تأیید انسانی (Human-in-the-loop) ارسال نکن.
9. هیچ‌وقت فاکتور cancelled، تقلبی یا نامعتبر را وارد تحلیل‌ها نکن.
10. هیچ‌وقت خرید ارگانیک (بدون کمپین) را به کمپین نسبت نده و در Lift حساب نکن.
11. هیچ‌وقت یک action ناموفق را کورکورانه تکرار نکن؛ اول علت را از لاگ بفهم.
12. هیچ‌وقت داده واقعی مشتری را در seed یا دمو استفاده نکن؛ فقط داده نمونه مصنوعی فارسی.

## ۱۴. شروع پیشنهادی (First-Session Checklist)

1. ریپازیتوری را کلون کن و `pnpm install` و سپس `supabase start` را اجرا کن.
2. همین فایل (MASTER-PROMPT) را بخوان و دستور `/audit-rls` را اجرا کن تا وضعیت اولیه RLS مشخص شود.
3. اولین migration پایه برای جدول‌های هسته (sellers، customers، invoices، items) را بساز.
4. RLS + policy برای همه جدول‌های tenant را فعال کن و دوباره /audit-rls را اجرا کن.
5. `/seed` را برای داده نمونه فارسی تکرارپذیر اجرا کن.
6. فاز اول Inventory (Stock Dead / Restock) را پیاده‌سازی کن — سریع‌ترین ارزش قابل‌اثبات با کمترین ریسک.
7. RFM را با قواعد قابل‌توضیح (آستانه‌های صریح R/F/M) پیاده‌سازی کن.
8. Action Engine + جدول Campaign + Control Group را بساز.
9. دو کمپین آزمایشی Treatment/Control اجرا کن و Lift و $$\Delta\text{NetProfit}$$ را بسنج.
10. اتصال SMS و payment را فقط پشت Kill Switch و با تأیید انسانی فعال کن.
11. `/ship preview` را اجرا کن و بعد از تأیید، به production برو.

دستورات پیشنهادی جلسه اول:

```bash
# ترمینال
git clone <repo-url> && cd <repo>
pnpm install
supabase start
```

سپس داخل Claude Code:

```bash
/audit-rls
/seed
/migrate add_core_tables
/ship preview
```

پایان — این سند مرجع کامل رفتار Claude Code در این پروژه است؛ با هر تغییر معماری، آن را به‌روز نگه دار.
