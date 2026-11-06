// «مسیر امروز»: the same few steps, in the same order, every day, so nobody wonders what to do next. Each step is done
// or not from the store's own data; the first one not done is «قدم بعدی». Pure (tests/today-path.test.mjs).

/**
 * @param {{ owner: boolean, todayRevenue: number, planItems: number, planApproved: boolean, calls: number, waiting: number }} s
 * @returns {{ steps: { key: string, text: string, href: string, done: boolean, note: string }[], next: string | null }}
 */
export function todayPath(s) {
  const fa = (n) => n.toLocaleString('fa-IR');
  const steps = [
    { key: 'sell', text: 'فروش‌های امروز را ثبت کنید', href: '/sell', done: s.todayRevenue > 0,
      note: s.todayRevenue > 0 ? 'امروز فروش ثبت شده؛ بقیه را هم ثبت کنید' : 'هنوز فروشی برای امروز ثبت نشده' },
    ...(s.owner ? [{ key: 'plan', text: 'برنامه امروز را تأیید کنید', href: '/#plan-h', done: s.planApproved || s.planItems === 0,
      note: s.planApproved ? 'تأیید شد' : s.planItems ? `${fa(s.planItems)} کار آماده` : 'امروز کاری لازم نیست' }] : []),
    { key: 'calls', text: 'به مشتری‌های همیشگی که مدتی نیامده‌اند پیام بدهید', href: '/#calls-h', done: s.calls === 0,
      note: s.calls ? `${fa(s.calls)} نفر` : 'کسی نمانده' },
    ...(s.owner ? [{ key: 'decide', text: 'به پیشنهادهای منتظر جواب بدهید', href: '/#dec-h', done: s.waiting === 0,
      note: s.waiting ? `${fa(s.waiting)} مورد` : 'چیزی منتظر نیست' }] : []),
  ];
  const next = steps.find((x) => !x.done);
  return { steps, next: next ? next.text : null };
}
