// The owner's system-status page (migration 0070), in plain language. Pure (no Next/DB imports) so it is unit-tested.
// JOBS mirrors the worker's timetable (scripts/worker.mjs; a test keeps them in step): the Persian name, when it
// runs, its attempts per slot, and how long without a success means it has fallen behind.

export const JOBS = {
  'shop-events': { fa: 'دریافت سفارش‌های فروشگاه اینترنتی', when: 'هر دقیقه', attempts: 1, lateAfterMin: 15 },
  outbox: { fa: 'ارسال پیام‌های صف', when: 'هر دقیقه', attempts: 1, lateAfterMin: 15 },
  'competitor-checks': { fa: 'بررسی قیمت رقبا', when: 'هر ساعت', attempts: 1, lateAfterMin: 180 },
  nightly: { fa: 'تحلیل شبانه، پیشنهادها و حسابداری خودکار', when: 'هر شب ۰۰:۴۰', attempts: 3, lateAfterMin: 26 * 60 },
  'notify-owner': { fa: 'پیامک صبح برای شما', when: 'هر روز ۰۹:۰۰', attempts: 3, lateAfterMin: 26 * 60 },
  'remind-sales': { fa: 'یادآوری شبانه ثبت فروش در بله', when: 'هر روز ۲۰:۳۰', attempts: 2, lateAfterMin: 26 * 60 },
  'train-models': { fa: 'آموزش مدل‌های پیش‌بینی', when: 'جمعه‌ها ۰۳:۰۰', attempts: 2, lateAfterMin: 8 * 1440 },
  'train-uplift': { fa: 'سنجش اثر کمپین‌ها برای هدف‌گیری', when: 'جمعه‌ها ۰۵:۰۰', attempts: 2, lateAfterMin: 8 * 1440 },
  'purge-runs': { fa: 'پاک‌سازی گزارش اجراهای قدیمی', when: 'هر روز ۰۵:۳۰', attempts: 2, lateAfterMin: 26 * 60 },
  'growth-pulse': { fa: 'پایش مربی رشد', when: 'هر ۳۰ دقیقه', attempts: 2, lateAfterMin: 90 },
  'publish-studio': { fa: 'انتشار محتوای تأییدشده', when: 'هر دقیقه', attempts: 1, lateAfterMin: 15 },
  'freshen-snapshots': { fa: 'به‌روز نگه داشتن خلاصه‌های امروز', when: 'هر ساعت', attempts: 1, lateAfterMin: 180 },
  'health-check': { fa: 'پایش سلامت و هشدار', when: 'هر ساعت', attempts: 1, lateAfterMin: 180 },
};

export const WORKER_STALE_MIN = 15;

/** ops_health checks in plain words: the alert phrase (owner SMS), what it measures, and what to do when it is not ok. */
export const CHECKS = {
  job_failures_24h: { why: 'یکی از محاسبه‌های شبانه این فروشگاه خطا داد؛ تحلیل‌های آن بخش ممکن است قدیمی باشند.', alert: 'محاسبه‌ای از فروشگاه شما ناموفق بود', fa: 'محاسبه ناموفق فروشگاه شما در ۲۴ ساعت', fix: 'شب بعد خودکار دوباره انجام می‌شود؛ اگر تکرار شد به پشتیبانی فنی خبر دهید.' },
  hours_since_nightly_analytics: { why: 'عددهای داشبورد و پیشنهادها از آخرین تحلیل موفق می‌آیند و دارند کهنه می‌شوند.', alert: 'تحلیل شبانه انجام نشده', fa: 'ساعت از آخرین تحلیل شبانه', fix: 'تحلیل‌ها قدیمی‌اند؛ وضعیت «تحلیل شبانه» را در «کارهای خودکار» پایین همین صفحه ببینید.' },
  messages_stuck_sending: { why: 'پیام‌هایی که بیش از یک ساعت در حال ارسال مانده‌اند یعنی سرویس پیامک جواب نمی‌دهد.', alert: 'پیام‌ها در ارسال گیر کرده‌اند', fa: 'پیام گیرکرده در حال ارسال', fix: 'سرویس پیامک پاسخ نمی‌دهد؛ اعتبار و اتصال پنل پیامک را بررسی کنید.' },
  queued_not_picked_up: { why: 'پیام‌ها ساخته شده‌اند ولی کسی آن‌ها را نفرستاده است.', alert: 'پیام‌ها در صف مانده‌اند', fa: 'پیامی که مدتی در صف مانده', fix: 'ارسال پیام خاموش است یا کار «ارسال پیام‌های صف» اجرا نمی‌شود.' },
  send_failure_rate_24h: { why: 'بخش زیادی از پیام‌های امروز ارسال نشدند.', alert: 'ارسال پیام‌ها خطا می‌دهد', fa: 'نرخ خطای ارسال پیام در ۲۴ ساعت', fix: 'اعتبار پنل پیامک یا شماره‌های نامعتبر را بررسی کنید.' },
  delivery_rate_drop: { why: 'پیام‌ها فرستاده می‌شوند ولی کمتر از قبل به گوشی مشتری می‌رسند.', alert: 'پیام‌ها به مشتری نمی‌رسند', fa: 'افت نرخ تحویل پیام', fix: 'اپراتور پیام‌ها را تحویل نمی‌دهد؛ متن یا خط ارسال را بررسی کنید.' },
  competitor_circuit_open: { why: 'سایت یک رقیب چند بار پاسخ نداد و بررسی‌اش موقتاً متوقف شده است.', alert: 'بررسی قیمت رقیب قطع شده', fa: 'اتصال رقیبی که موقتاً قطع شده', fix: 'سایت رقیب پاسخ نمی‌دهد؛ خودکار دوباره امتحان می‌شود.' },
  model_drift: { why: 'مشتری‌های امروز با داده‌ای که مدل با آن آموزش دیده فرق دارند.', alert: 'مدل‌های پیش‌بینی نیاز به به‌روزرسانی دارند', fa: 'مدل‌هایی که الگوی داده‌شان عوض شده', fix: 'آموزش هفتگی خودکار مدل را به‌روز می‌کند؛ تا آن موقع قاعده‌های ساده جایگزین‌اند.' },
  owner_notification_failed_24h: { why: 'پیامکی که باید به شما می‌رسید ارسال نشد.', alert: 'پیامک به شما نرسیده', fa: 'پیامک ناموفق به شما در ۲۴ ساعت', fix: 'شماره همراه شما در تنظیمات یا اعتبار پنل پیامک را بررسی کنید.' },
  minutes_since_scheduler: { why: 'کارهای خودکار (تحلیل، ارسال پیام، حسابداری خودکار) تا وقتی زمان‌بند روشن نشود انجام نمی‌شوند.', alert: 'کارهای خودکار متوقف شده‌اند', fa: 'دقیقه از آخرین فعالیت زمان‌بند', fix: 'زمان‌بند خاموش است؛ کارهای خودکار انجام نمی‌شوند. سرور worker را دوباره روشن کنید.' },
  sms_credit: { why: 'با مصرف هفت روز گذشته، اعتبار پنل پیامک به‌زودی تمام می‌شود.', alert: 'اعتبار پنل پیامک رو به پایان است', fa: 'روزهای باقی‌مانده اعتبار پیامک', fix: 'پیش از تمام شدن، پنل پیامک را شارژ کنید؛ بی‌اعتبار، پیام‌ها بعد از سه تلاش ناموفق می‌مانند و دوباره فرستاده نمی‌شوند.' },
  scheduled_job_failures_24h: { why: 'یکی از کارهای خودکار در ۲۴ ساعت گذشته ناموفق بود.', alert: 'یک کار خودکار ناموفق بود', fa: 'کار خودکار ناموفق در ۲۴ ساعت', fix: 'در جدول کارهای خودکار ببینید کدام؛ خودکار دوباره امتحان می‌شود.' },
};

const minutesSince = (iso, now) => (iso ? (now.getTime() - new Date(iso).getTime()) / 60000 : null);

/**
 * The state of one job: ok | running | retrying | failed | late | never, with a sentence for the owner.
 * row: the job's last run from system_status (or undefined), now: Date.
 */
export function jobState(job, row, now) {
  const info = JOBS[job];
  if (!row) return { state: 'never', text: 'هنوز اجرا نشده است' };
  const sinceOk = minutesSince(row.last_success_at, now);
  if (row.status === 'running') return { state: 'running', text: 'در حال اجرا' };
  if (row.status === 'failed') {
    return row.attempts < (info?.attempts ?? 1)
      ? { state: 'retrying', text: 'ناموفق بود؛ خودکار دوباره امتحان می‌شود' }
      : { state: 'failed', text: (info?.attempts ?? 1) > 1 ? 'چند بار ناموفق بود؛ در نوبت بعد دوباره اجرا می‌شود' : 'ناموفق بود؛ در نوبت بعد دوباره اجرا می‌شود' };
  }
  if (info && (sinceOk === null || sinceOk > info.lateAfterMin)) return { state: 'late', text: 'از زمان معمولش عقب افتاده است' };
  return { state: 'ok', text: 'سالم' };
}

/**
 * The verdict on top of the page: { level: success | warning | danger, title, text }.
 * status: the system_status() result; now: Date.
 */
export function overall(status, now) {
  const w = status.worker_minutes === null || status.worker_minutes === undefined ? null : Number(status.worker_minutes);
  if (w === null) {
    return { level: 'warning', title: 'زمان‌بند خودکار هنوز راه‌اندازی نشده است',
      text: 'تا وقتی worker روی سرور اجرا نشود، تحلیل‌ها، پیشنهادها و ثبت‌های خودکار انجام نمی‌شوند (راهنما: docs/deploy.md).' };
  }
  // 0114: a worker started every few minutes by an outside timer says so in its heartbeat
  const staleAfter = Math.max(WORKER_STALE_MIN, Number(status.worker_stale_after ?? 0));
  if (w > staleAfter) {
    return { level: 'danger', title: 'کارهای خودکار متوقف شده‌اند',
      text: `زمان‌بند ${Math.round(w).toLocaleString('fa-IR')} دقیقه است که فعالیتی نداشته؛ سرور worker را دوباره روشن کنید.` };
  }
  const rows = new Map((status.jobs ?? []).map((j) => [j.job, j]));
  const states = Object.keys(JOBS).map((k) => jobState(k, rows.get(k), now).state);
  const checks = status.health?.checks ?? [];
  if (states.includes('failed') || checks.some((c) => c.status === 'critical')) {
    return { level: 'danger', title: 'مشکلی هست که باید دیده شود', text: 'جزئیات و کاری که باید کرد در بخش‌های زیر آمده است.' };
  }
  if (states.some((s) => s === 'late' || s === 'retrying') || checks.some((c) => c.status === 'warn')) {
    return { level: 'warning', title: 'همه‌چیز کار می‌کند، با یک هشدار', text: 'سامانه خودش دوباره تلاش می‌کند؛ اگر تا فردا ماند، بررسی کنید.' };
  }
  return { level: 'success', title: 'همه‌چیز خودکار کار می‌کند', text: 'لازم نیست کاری انجام دهید؛ تصمیم‌های شما (اگر باشد) پایین‌تر آمده است.' };
}
