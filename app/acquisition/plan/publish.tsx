'use client';
import Link from 'next/link';
import { useEffect, useState } from 'react';
import { ShareButtons } from '../../i/[code]/share-buttons';
import { faToman } from '@/lib/format';

export function Publish({
  channel,
  code,
  audience,
  labels,
  channels,
  split,
}: {
  channel: string;
  audience: string;
  labels: Record<string, string>;
  code: string | null;
  channels: readonly string[];
  split: { channel: string; amount: number }[];
}) {
  const [origin, base] = useState('');
  useEffect(() => base(window.location.origin), []);
  const [via, change] = useState(channel);
  const [message, edit] = useState(
    'برای انتخاب بهتر، قیمت و موجودی را در ویترین ببینید. کالای مورد نظرتان را انتخاب کنید و «می‌خواهم» را بزنید تا راهنمایی‌تان کنیم.',
  );
  const url = code && origin ? origin + '/s/' + code + '?via=' + via : '';
  return (
    <details className="card card-body">
      <summary>دعوت از مخاطب و پیوند اختصاصی هر کانال</summary>
      <Link href="/content/studio">ساخت تصویر و متن برای این برنامه</Link>
      <p>مخاطب برنامه · {audience}</p>
      {split.map((x) => (
        <p key={x.channel}>
          سهم پیشنهادی از مانده بودجه · {labels[x.channel]} تا {faToman(x.amount)}
        </p>
      ))}
      {!code ? (
        <Link href="/inquiries#shop-h">ابتدا ویترین فروشگاه را فعال کنید</Link>
      ) : (
        <>
          <label>
            این پیوند را کجا می‌گذارید؟
            <select value={via} onChange={(e) => change(e.target.value)}>
              {channels.map((c) => (
                <option key={c} value={c}>
                  {labels[c]}
                </option>
              ))}
            </select>
          </label>
          <p>
            {via === 'instagram'
              ? 'در استوری یا بیو، یک کالای موجود و یک دعوت روشن نشان دهید.'
              : via === 'offline'
                ? 'در محل فروش پیوند را در اختیار متقاضی بگذارید.'
                : via === 'referral'
                  ? 'برای پاداش معرفی، پیوند معرف را از پرونده مشتری بگیرید. این پیوند فقط منبع را ثبت می‌کند.'
                  : 'برای مقایسه منبع‌ها، در هر کانال فقط همان پیوند را استفاده کنید.'}
          </p>
          <label>
            پیش‌نویس قابل ویرایش
            <textarea value={message} maxLength={500} onChange={(e) => edit(e.target.value)} />
          </label>
          {url && (
            <>
              <a dir="ltr" href={url} rel="noopener noreferrer" target="_blank">
                {url}
              </a>
              {message.trim() && <ShareButtons text={message} url={url} />}
            </>
          )}
          <small>
            فقط هنگام ایجاد پرونده تازه از درخواست ویترین، منبع پیوند ثبت می‌شود. بازدید را نمی‌شماریم. ارسال
            مجدد پیوند در کانال دیگر می‌تواند منبع را اشتباه نشان دهد.
          </small>
        </>
      )}
    </details>
  );
}
