'use client';
import { useState } from 'react';

// The server receives just one value for each answer, including legacy free text.
export function Choice({
  name,
  items,
  value = '',
  limit = 100,
}: {
  name: string;
  items: string[];
  value?: string;
  limit?: number;
}) {
  const options = [...new Set(items.filter((t) => t && t.length <= limit))];
  const [custom, set] = useState(!!value && !options.includes(value));
  const [text, write] = useState(value);
  return (
    <>
      <select
        name={custom ? undefined : name}
        value={custom ? '__custom' : text}
        onChange={(e) => {
          const v = e.target.value;
          set(v === '__custom');
          write(v === '__custom' ? '' : v);
        }}
      >
        <option value="">انتخاب نشده</option>
        {options.map((t) => (
          <option key={t}>{t}</option>
        ))}
        <option value="__custom">گزینه دیگر</option>
      </select>
      {custom && (
        <input
          name={name}
          aria-label="پاسخ اختصاصی"
          value={text}
          maxLength={limit}
          onChange={(e) => write(e.target.value)}
        />
      )}
    </>
  );
}
