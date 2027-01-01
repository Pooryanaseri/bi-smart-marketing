'use client';
import { useEffect, useState } from 'react';
import { FilterLink } from '../filter-link';
import { markOpened } from './actions';

export function Opened({path}:{path:'history'|'partial'|'new'}){
  const [saved,setSaved]=useState(false);
  useEffect(()=>{
    const timer=setTimeout(()=>{void markOpened(path).then(setSaved).catch(()=>setSaved(false));},300);
    return ()=>clearTimeout(timer);
  },[path]);
  return <p>{saved?'باز شدن گزارش ثبت شد. ':''}<FilterLink href="/service-review">بازگشت به شروع همکاری</FilterLink></p>;
}
