# Claude Code Starter Kit — پلتفرم BI و بازاریابی هوشمند (چندمستاجری)
راهنمای نصب و نگاشت این کیت به سند «پرامپت Claude Code».

## نصب
1. پوشه `.claude/` را در ریشه پروژه کپی کنید (یا کل این پوشه را روی پروژه Overlay کنید).
2. فایل `CLAUDE.md` را در ریشه پروژه قرار دهید.
3. در Claude Code اجرا کنید: `/audit-rls` برای بررسی پایه.
4. قبل از هر Migration: `/migrate` و قبل از انتشار: `/ship`.

## ساختار
| مسیر | کارکرد |
|---|---|
| `README.md` | راهنمای نصب، نگاشت و قواعد کیت. |
| `CLAUDE.md` | قانون اساسی معماری، امنیت، فرایند و تکمیل کار. |
| `.claude/settings.json` | Hookها و مجوزها و منع عملیات پرخطر. |
| `.claude/commands/migrate.md` | گردش ساخت و آزمون Migration امن. |
| `.claude/commands/seed.md` | دستور تولید داده نمونه تکرارپذیر. |
| `.claude/commands/audit-rls.md` | ممیزی خودکار RLS و دسترسی. |
| `.claude/commands/ship.md` | فهرست کنترل انتشار Vercel. |
| `.claude/agents/db-reviewer.md` | بازبینی مستقل طرح پایگاه داده. |
| `.claude/agents/data-scientist.md` | اعتبارسنجی تحلیل‌ها و مدل‌ها. |
| `.claude/agents/security-auditor.md` | بازبینی امنیت و حریم خصوصی. |
| `.claude/agents/ux-critic.md` | نقد تجربه فارسی و راست‌چین. |
| `.claude/skills/project-constitution/SKILL.md` | معماری و قراردادهای عمومی پروژه. |
| `.claude/skills/tenant-isolation/SKILL.md` | جداسازی داده و آزمون مستأجرها. |
| `.claude/skills/business-guardrails/SKILL.md` | محدودیت‌های اخلاقی و سودمحور. |
| `.claude/skills/supabase-migrations/SKILL.md` | الگوی Migration امن Supabase. |
| `.claude/skills/rfm-segmentation/SKILL.md` | بخش‌بندی چرخه عمر مشتری با RFM. |
| `.claude/skills/market-basket-recommender/SKILL.md` | پیشنهادگر سبد بازار و محصولات. |
| `.claude/skills/campaign-orchestration/SKILL.md` | مدیریت امن کمپین و اقدام. |
| `.claude/skills/persian-rtl-design-system/SKILL.md` | طراحی رابط فارسی و راست‌چین. |

## نگاشت به سند پرامپت
| اسکیل | بخش مرتبط سند |
|---|---|
| `business-guardrails` | گاردریل‌های صفحات ۹، ۱۰ و ۱۳؛ قواعد تخفیف، فوریت واقعی و تأیید قیمت. |
| `tenant-isolation` | امنیت صفحه ۱۴ و مدل چندمستاجری با `seller_id` و RLS. |
| `supabase-migrations` | ایدمپوتنسی و Jobهای صفحه ۱۶؛ Migrationهای قابل تکرار و ایمن. |
| `project-constitution` | فازبندی صفحه ۱۸ و مرز ماژول‌ها و تحویل مرحله‌ای. |
| `rfm-segmentation` | هوش مشتری و پیروزی‌های BI فاز ۱. |
| `market-basket-recommender` | موتور پیشنهاد، سبد بازار و اقدامات فاز ۱ و ۲. |
| `campaign-orchestration` | Action Engine، کمپین، Wallet، Loyalty، Tone Engine و ثبت نتیجه در فاز ۲. |
| `persian-rtl-design-system` | داشبوردهای فارسی، تقویم جلالی و تجربه کاربری. |

## قواعد طلایی (خلاصه)
- هر جدول دامنه‌ای `seller_id` دارد؛ RLS و آزمون جداسازی مستأجر الزامی است.
- فوریت کاذب، کمبود ساختگی و ادعای بی‌پایه ممنوع است؛ فقط محرک واقعی مجاز است.
- ارزشمند بودن مشتری به‌تنهایی دلیل تخفیف نیست؛ فقط سود خالص افزایشی مثبت مجوز پیشنهاد است.
- کاهش خودکار قیمت یا اعمال تخفیف بدون تأیید انسانی ممنوع است.
- پیام پرریسک باید پیش از اجرا تأیید انسانی و در Audit Log ثبت شود.
- خرید لغوشده، مرجوعی و مشکوک به تقلب از تحلیل‌ها حذف می‌شود.
- Job پس‌زمینه باید tenant-aware، ایدمپوتنت، قابل Retry و دارای مسیر Dead-Letter باشد.
- رمزنگاری، Least Privilege، RBAC، ماسک PII و Audit Log کامل الزامی است.

## توسعه کیت
اسکیل جدید را با نام kebab-case بسازید؛ frontmatter شامل `name` انگلیسی و `description` فارسی داشته باشد؛ حجم آن کمتر از ۵۰۰ خط بماند؛ جزئیات بلند را به `references/` و منطق تکراری را به `scripts/` منتقل کنید. نام مسیرها و شناسه‌های کد انگلیسی و تمام نثر و عنوان‌ها فارسی باشند.
