export type Factors = { impact?: string; confidence?: number; effort?: number; expense?: number; delay?: number; urgency?: number; severity?: number; due?:string };
export const outcomes = ['رفع شده','بهبود یافته','بدون تغییر','بدتر شده','داده کافی برای قضاوت وجود ندارد','نیازمند بازنگری مربی'];
export function rank(b: Factors, day: string, aligned=false) {
  // Optional estimates only break close ties. Missing inputs are neutral.
  const level=(v?:number)=>[1,2,3].includes(Number(v))?Number(v):2;
  const value=b.impact==='both'?2:['profit','revenue'].includes(b.impact??'')?1:0;
  const bonus=(value+level(b.confidence)-2+6-level(b.effort)-level(b.expense)-level(b.delay))/20;
  return (b.due && b.due<=day?10:0)+level(b.urgency)+level(b.severity)+(aligned?0.5:0)+bonus;
}
type Issue={id:string;topic:string;related?:string[]};
export function connected(a:Issue,b:Issue){
  if (a.id===b.id || a.topic==='other'|| b.topic==='other') return false;
  return a.topic===b.topic || !!a.related?.includes(b.topic)||!!b.related?.includes(a.topic) ||
    [['reach','sales'],['convert','sales'],['basket','sales'],['margin','price'],['return','service']].some(pair=>pair.includes(a.topic)&&pair.includes(b.topic));
}
