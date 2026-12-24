'use client';
import { useState } from 'react';

export function OwnerFields() {
  const [self, setSelf] = useState(false);
  return <>
    <label><input type="checkbox" name="self_owner" checked={self} onChange={e => setSelf(e.target.checked)} /> خودم مالک این کسب‌وکار هستم</label>
    {self ? <p className="muted">فروشگاه به حساب مدیر فعلی متصل می‌شود. از فهرست فروشگاه‌ها «ورود به فروشگاه من (مالک)» را بزنید. از منو به مدیریت سرویس دسترسی دارید.</p> :
      <>
        <label>شماره همراه مالک<input name="owner_phone" inputMode="tel" dir="ltr" autoComplete="off" /></label>
        <label>ایمیل مالک<input name="owner_email" type="email" dir="ltr" autoComplete="off" /></label>
        <label><input type="checkbox" name="owner_existing" /> مالک از قبل حساب دارای رمز دارد</label>
        <small>برای حساب موجود فقط همان شماره یا ایمیل ورود مالک را بنویسید. برای حساب تازه، دست‌کم یکی را وارد کنید.</small>
      </>}
  </>;
}
