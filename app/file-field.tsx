'use client';

import { useState } from 'react';

/**
 * A file picker in Persian: the browser's own one says «Choose File / No file chosen» in the browser's language. The
 * real input stays in the form (and in the tab order, visually hidden); the button and the chosen name are ours.
 */
export function FileField({ id, name, accept, required }: { id: string; name: string; accept: string; required?: boolean }) {
  const [file, setFile] = useState<string | null>(null);
  return (
    <div className="file-field">
      <input id={id} name={name} type="file" accept={accept} required={required} className="file-input"
        onChange={(e) => setFile(e.target.files?.[0]?.name ?? null)} />
      <label htmlFor={id} className="btn file-btn">📄 انتخاب فایل</label>
      <span className={file ? 'file-name' : 'file-name muted'} dir="auto">{file ?? 'هنوز فایلی انتخاب نشده'}</span>
    </div>
  );
}
