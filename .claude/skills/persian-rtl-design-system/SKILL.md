---
name: persian-rtl-design-system
description: سیستم طراحی راستبهچپ فارسی با Design Token، تاریخ شمسی و اعداد فارسی، الگوهای داشبورد BI و اخلاق رابط؛ مرجع الزامی هر کامپوننت UI پلتفرم.
---

# هدف
تجربه کاربری راستبهچپ، خوانا و صادقانه برای فروشندگان ایرانی: تاریخ شمسی، اعداد فارسی، بدون countdown جعلی و بدون گزینه pre-checked.

# زمان استفاده
- ساخت هر صفحه داشبورد، کارت KPI یا فرم
- طراحی قالب پیامهای کمپین و گزارشهای خروجی

# Design Token
```json
{
  "colors": {
    "primary": "#0F766E",
    "primaryHover": "#115E59",
    "surface": "#FFFFFF",
    "surfaceMuted": "#F8FAFC",
    "border": "#E2E8F0",
    "textPrimary": "#0F172A",
    "textSecondary": "#475569",
    "success": "#16A34A",
    "warning": "#D97706",
    "danger": "#DC2626"
  },
  "spacing": {
    "unit": 4,
    "xs": 4, "sm": 8, "md": 16, "lg": 24, "xl": 40
  },
  "radius": { "sm": 6, "md": 10, "lg": 16, "full": 9999 },
  "shadow": {
    "sm": "0 1px 2px rgba(15,23,42,0.08)",
    "md": "0 4px 12px rgba(15,23,42,0.10)"
  },
  "typography": {
    "fontFamily": "Vazirmatn",
    "sizeXs": 12, "sizeSm": 14, "sizeMd": 16, "sizeLg": 20, "sizeXl": 28,
    "lineHeight": 1.7
  }
}
```

# قواعد RTL
- `dir="rtl"` در root و `lang="fa"`
- فقط پراپرتیهای منطقی: `margin-inline-start`, `margin-inline-end`, `padding-inline-end`
- ممنوع: `margin-left`, `padding-right`, `text-align: left/right` خام
- آیکنهای جهتدار (فلش، back) در حالت RTL آینه شوند (`scaleX(-1)`)؛ آیکنهای مفهومی (لوگو، play) نه
- نمودارها محور و Tooltip راستبهچپ خوانا باشند

# تاریخ و عدد
- تاریخ: تقویم **جلالی** با `Intl.DateTimeFormat('fa-IR-u-ca-persian')` یا `moment-jalaali`
- اعداد: ارقام فارسی (۰۱۲۳۴۵۶۷۸۹) در UI؛ ارقام لاتین فقط در API/CSV
- جداکننده هزارگان: «٬» — مثال: ۱٬۲۴۵٬۰۰۰
- جداکننده اعشار: «٫» — مثال: ۱۲٫۵
- واحد پول: **تومان** (نه ریال در UI فروشنده)

# الگوهای داشبورد BI
- **KPI Card**: مقدار + تغییر نسبت به دوره قبل (فلش + درصد) + اسپارک‌لاین کوچک
- **مقایسه با دوره قبل**: همیشه پنجره هماندازه (این ماه / ماه قبل)
- **Funnel**: مراحل از راست به چپ با نرخ تبدیل بین مرحلهها
- **Cohort**: ماتریس با رنگ تدریجی، ردیف = ماه ورود مشتری
- **Drill-down**: کلیک روی KPI → جدول ریز با فیلتر همان دوره
- حالتهای الزامی: **empty** (پیام فارسی + CTA)، **loading** (skeleton)، **error** (پیام + دکمه تلاش مجدد)

# انتخاب نمودار
| هدف | نمودار مناسب |
|---|---|
| روند فروش در زمان | Line chart |
| مقایسه سگمنتها | Bar chart افقی (RTL) |
| ترکیب سبد/کانال | Stacked bar (نه Pie چندبرشی) |
| توزیع ارزش مشتری | Histogram |
| سود نسبت به تخفیف | Scatter با خط روند |

# دسترسپذیری
- کنتراست متن حداقل 4.5:1 (متن عادی) و 3:1 (متن بزرگ)
- Focus ring مرئی روی همه عناصر تعاملی
- ناوبری کامل با کیبورد و ترتیب Tab منطقی در RTL
- متن جایگزین برای آیکنها و aria-label فارسی

# اخلاق رابط (GR-02)
- ممنوع: countdown جعلی، دکمهها/تأییدهای pre-checked، پیام «فقط تا امروز» بدون رویداد واقعی
- هر محدودیت یا ددلاین نمایشدادهشده باید در `events_calendar` قابل اثبات باشد
- Consent همیشه opt-in صریح و بدون پیشانتخاب

# تست پذیرش
- [ ] layout در `dir="rtl"` بدون سرریز یا ترتیب معکوس عناصر
- [ ] همه تاریخها جلالی و اعداد با جداکننده «٬»
- [ ] تست کنتراست روی primary و textPrimary پاس
- [ ] ناوبری کیبورد در فرم اصلی بدون موس کامل
- [ ] هیچ کامپوننتی countdown بدون رویداد واقعی رندر نمیکند

# ارجاعات
- [business-guardrails](../business-guardrails/SKILL.md) — GR-02
- [campaign-orchestration](../campaign-orchestration/SKILL.md) — قالب پیام
