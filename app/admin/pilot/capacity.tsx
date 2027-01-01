'use client';
import {useState} from 'react';
import {faInt} from '@/lib/format';

export function Capacity(){
  const [v,set]=useState<Record<string,number>>({});
  const fields=['ساعت خدمت هفتگی','ذخیره زمان (درصد)','فروشگاه تازه در هفته','دقیقه اضافه هر شروع','دقیقه جلسه هفتگی هر فروشگاه','دقیقه آماده‌سازی و پیگیری','دقیقه بررسی و تصمیم'];
  const [hours,reserve,added,start,meeting,prep,review]=fields.map(k=>v[k]);
  const per=meeting+prep+review;
  const budget=hours*60*(1-reserve/100)-added*start;
  const valid=fields.every(k=>Number.isFinite(v[k])&&v[k]>=0)&&reserve<=100&&hours<=168&&Number.isInteger(added)&&per>0;
  return <details><summary>برآورد ظرفیت هفتگی هر مربی</summary>
    <p>برای هر بخش، زمان غیرتکراری را از هفته‌های واقعی وارد کن. زمان شروع فقط کار اضافه هفته اول است. این اعداد ذخیره نمی‌شوند.</p>
    {fields.map(k=><label key={k}>{k}<input type="number" min="0" max={k===fields[1]?100:undefined} onChange={e=>set({...v,[k]:e.target.valueAsNumber})}/></label>)}
    <p role="status">{valid?'ظرفیت کل با احتساب فروشگاه‌های تازه · '+faInt(Math.max(0,Math.floor(budget/per)))+' فروشگاه'+(budget<added*per?' · برای شروع‌های جدید زمان کافی نیست.':''):'همه زمان‌ها و تعداد را وارد کن. مجموع دقایق هر فروشگاه باید مثبت باشد.'}</p>
  </details>
}
