// No forecast is invented: rank observable exceptions, not promised sales uplift.
export function portfolioSignal(s, urgentTasks = 0) {
  const known = s.goalVisible && Number(s.target) > 0 && s.actual != null && s.pace != null;
  const progress = known ? 100 * Number(s.actual) / Number(s.target) : null;
  const gap = known ? Number(s.pace) - progress : null;
  const remaining = known ? Math.max(0, Number(s.target) - Number(s.actual)) : null;
  const reasons = [];
  if (Number(s.openCases) > 0) reasons.push({level:3, key:'case', text:'پرونده باز رسیدگی'});
  if (Number(s.due) > 0) reasons.push({level:3, key:'due', text:'موعد پیگیری رسیده است'});
  if (urgentTasks > 0) reasons.push({level:3, key:'task', text:'کار فوری ثبت‌شده در برنامه پشتیبانی'});
  if (gap !== null && gap > 10 && remaining > 0) reasons.push({level:gap >= 25 || Number(s.remainingDays) <= 7 ? 3 : 2,key:'goal',text:'عقب‌تر از مسیر درآمد فروش'});
  if (s.subscriptionDays != null && Number(s.subscriptionDays) <= 10) reasons.push({level:Number(s.subscriptionDays) <= 3 ? 3 : 2,key:'renewal',text:Number(s.subscriptionDays) < 0 ? 'پایان دوره اشتراک' : 'اشتراک رو به پایان'});
  if (Array.isArray(s.agents) && !s.agents.length) reasons.push({level:3,key:'unassigned',text:'بدون پشتیبان فعال'});
  if (s.tasksVisible && s.agents?.some(a => a.idle)) reasons.push({level:2,key:'idle',text:'۷ روز بدون ثبت کار'});
  if (Number(s.pending) > 0) reasons.push({level:1,key:'pending',text:'پیشنهاد منتظر تصمیم مالک'});
  if (s.goalVisible && !known) reasons.push({level:1,key:'missing',text:'هدف درآمد فعال ندارد'});
  const priority = reasons.reduce((n,r)=>Math.max(n,r.level),0);
  return {priority,reasons,progress,gap,remaining,renewal:reasons.some(r=>r.key==='renewal'),behind:reasons.some(r=>r.key==='goal')};
}
export function comparePortfolio(a,b) {
  return b.signal.priority-a.signal.priority || b.signal.reasons.length-a.signal.reasons.length || (b.signal.gap??-Infinity)-(a.signal.gap??-Infinity) || a.name.localeCompare(b.name,'fa') || a.id.localeCompare(b.id);
}
