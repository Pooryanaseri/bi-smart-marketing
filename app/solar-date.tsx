'use client';
import { useState } from 'react';
import { jalaliToIso, isoToJalali } from '@/lib/jalali.mjs';
import { toLatinDigits } from '@/lib/digits.mjs';
function show(d: string) {
  if (!d) return '';
  const { jy, jm, jd } = isoToJalali(d);
  return [jy, jm, jd].map((v) => String(v).padStart(2, '0')).join('/');
}
function parse(raw: string) {
  const v = toLatinDigits(raw.trim()).replace(/-/g, '/');
  if (!/^1[34]\d\d\/\d{1,2}\/\d{1,2}$/.test(v)) return '';
  const [y, m, d] = v.split('/').map(Number);
  if (m < 1 || m > 12 || d < 1 || d > 31) return '';
  const iso = jalaliToIso(y, m, d),
    j = isoToJalali(iso);
  return j.jy === y && j.jm === m && j.jd === d ? iso : '';
}
export default function SolarDate({
  name,
  defaultValue = '',
  min,
  required,
  notify,
}: {
  name?: string;
  defaultValue?: string;
  min?: string;
  required?: boolean;
  notify?: (iso: string) => void;
}) {
  const [raw, set] = useState(() => show(defaultValue));
  const iso = parse(raw),
    bad = !!raw && (!iso || (!!min && iso < min));
  return (
    <>
      <input
        dir="ltr"
        placeholder="۱۴۰۵/۰۱/۰۱"
        required={required}
        value={raw}
        maxLength={10}
        aria-invalid={bad}
        onChange={(e) => {
          const s = e.target.value,
            v = parse(s);
          set(s);
          e.target.setCustomValidity(!s || (v && (!min || v >= min)) ? '' : 'تاریخ شمسی معتبر وارد کنید');
          notify?.(s && !v ? 'invalid' : v);
        }}
        onBlur={() => {
          if (iso) set(show(iso));
        }}
      />
      {name && <input type="hidden" name={name} value={bad ? 'invalid' : iso} />}
      <small>
        {bad ? (min && iso ? 'از ' + show(min) + ' به بعد' : 'تاریخ معتبر وارد کنید') : 'شمسی · سال/ماه/روز'}
      </small>
    </>
  );
}
export function SolarTime({ change }: { change: (s: string) => void }) {
  const [day, setDay] = useState(''),
    [time, setTime] = useState('');
  const update = (d: string, t: string) => {
    setDay(d);
    setTime(t);
    change(!d && !t ? '' : d && d !== 'invalid' && t ? d + 'T' + t : 'invalid');
  };
  return (
    <>
      <SolarDate notify={(v) => update(v, time)} />
      <input aria-label="ساعت تهران" type="time" value={time} onChange={(e) => update(day, e.target.value)} />
      {!!day !== !!time && <small>روز و ساعت را با هم تعیین کنید.</small>}
    </>
  );
}
