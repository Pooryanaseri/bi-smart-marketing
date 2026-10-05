// Shared helpers for CLI scripts: connection string + safety guards.
const LOCAL_HOSTS = new Set(['localhost', '127.0.0.1', '::1', '[::1]']);

export function databaseUrl(varName = 'DATABASE_URL') {
  const url = process.env[varName]?.trim();
  if (!url) {
    console.error(`❌ ${varName} تنظیم نشده است / ${varName} is not set (see .env.example).`);
    process.exit(2);
  }
  return url;
}

export function isLocalDatabase(url) {
  try {
    return LOCAL_HOSTS.has(new URL(url).hostname);
  } catch {
    return false;
  }
}

/**
 * Refuse destructive or seed operations anywhere but a local database,
 * unless the caller passes an explicit override flag.
 */
export function assertLocalOrOverride(url, { action, overrideFlag }) {
  if (process.env.NODE_ENV === 'production') {
    console.error(`❌ «${action}» در NODE_ENV=production مجاز نیست / refused in production.`);
    process.exit(2);
  }
  if (!isLocalDatabase(url) && !process.argv.includes(overrideFlag)) {
    console.error(
      `❌ «${action}» فقط روی پایگاه داده محلی مجاز است / only allowed on a local database.\n` +
        `   برای پایگاه داده غیرمحلی و غیرتولیدی: ${overrideFlag}`
    );
    process.exit(2);
  }
}
