export const labels={insufficient:'داده ناکافی',early:'شواهد اولیه',mixed:'شواهد متناقض',ready:'شواهد کافی برای بررسی اقدام'};
export type Level=keyof typeof labels;
export const guidance:Record<Level,string>={
 insufficient:'ثبت اطلاعات را ادامه دهید.',
 early:'ابتدا یک آزمایش محدود با تأیید مربی انجام دهید.',
 mixed:'پیش از اجرا، علت اختلاف را با مربی بررسی کنید.',
 ready:'پیشنهاد را برای تصمیم به مربی ارائه کنید.'
};
// Descriptive comparisons only. These thresholds are operating rules, not p-values.
export function comparisonLevel(known:boolean,conflict:boolean,orders:number,days:number,coverage:number):Level{
 if(!known)return 'insufficient';
 if(conflict)return 'mixed';
 return orders>=30&&days>=10&&coverage>=.8?'ready':'early';
}
export function rateLevel(k:number,n:number,coverage:number){
 if(!Number.isInteger(n)||!Number.isInteger(k)||n<1||k<0||k>n||!Number.isFinite(coverage)||coverage<.5)return {level:'insufficient' as Level,lo:null,hi:null};
 const z=1.96,p=k/n,d=1+z*z/n,center=(p+z*z/(2*n))/d,half=z*Math.sqrt(p*(1-p)/n+z*z/(4*n*n))/d;
 const level:Level=n<10?'insufficient':coverage<.8||half>.1?'early':'ready';
 return {level,lo:Math.max(0,center-half),hi:Math.min(1,center+half)};
}
export function effectLevel(value:number|null,radius:number|null,n:number):Level{
 if(value==null||radius==null||n<10||radius<0||!Number.isFinite(value+radius))return 'insufficient';
 if(n<30||radius===0||Math.abs(value)<=radius)return 'early';
 return 'ready';
}
