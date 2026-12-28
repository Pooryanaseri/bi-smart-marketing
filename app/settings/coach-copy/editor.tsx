'use client';
import { useState } from 'react';
import { scripts, topics, type Topic } from '@/modules/hub/guide';
export function Editor({
  custom,
  topic,
  body,
  store,
  save,
}: {
  custom: boolean;
  topic: Topic;
  body: string;
  store: string;
  save: (f: FormData) => Promise<void>;
}) {
  const [message, set] = useState(body),
    [n, next] = useState(0);
  const preview = message
    .replaceAll('{فروشگاه}', store)
    .replaceAll('{کالا}', 'مدل انتخابی')
    .replaceAll('{referral_code}', 'R1234567');
  return (
    <form id={topic} action={save} className="card card-body" style={{ display: 'grid', gap: 12, minWidth: 0 }}>
      <h2>{topics[topic]}</h2>
      <input type="hidden" name="topic" value={topic} />
      <input type="hidden" name="original" value={body} />
      <label>
        متن پیامک
        <textarea
          style={{ width: '100%' }}
          name="body"
          value={message}
          minLength={10}
          required
          maxLength={400}
          rows={4}
          onChange={(e) => set(e.target.value)}
        />
      </label>
      <small>
        {topic === 'referral_invite'
          ? 'کد اختصاصی هر نفر با {referral_code} در متن قرار می‌گیرد.'
          : 'نام کالا با {کالا} در متن قرار می‌گیرد.'}{' '}
        برای نام فروشگاه از {'{فروشگاه}'} استفاده کن.
      </small>
      <div className="inline-form">
        <button
          type="button"
          className="btn"
          onClick={() => {
            set(scripts[topic][n]);
            next(1 - n);
          }}
        >
          بازنویسی با مربی رشد
        </button>
        <button type="button" className="btn" onClick={() => set(body)}>
          برگرداندن ویرایش
        </button>
      </div>
      <p style={{ overflowWrap: 'anywhere' }}>نمونه · {preview}</p>
      <button className="btn btn-primary" disabled={message === body}>
        ذخیره برای پیام‌های بعدی
      </button>
      {custom && <button className="btn" type="submit" name="reset" value="1" formNoValidate>برگشت به متن اپ</button>}
    </form>
  );
}
