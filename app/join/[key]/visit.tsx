'use client';
import { createContext, useContext, useEffect, useRef, useState, type ReactNode } from 'react';
const Context = createContext({ token: '', open: () => {} });
export const useVisit = () => useContext(Context);
export default function Visit({
  code,
  page,
  title,
  alternate,
  store,
  detail,
  record,
  children,
}: {
  code: string;
  page: string;
  title: string;
  alternate?: string;
  store: string;
  detail: string;
  record: (code: string, page: string, token: string, form: boolean) => Promise<void>;
  children: ReactNode;
}) {
  const [token, set] = useState('');
  const seen = useRef(false);
  useEffect(() => {
    try {
      const key = 'visit:' + page;
      let id = sessionStorage.getItem(key) ?? '';
      if (!id || Date.now() - Number(sessionStorage.getItem(key + ':at')) > 86400000) {
        id = crypto.randomUUID();
        sessionStorage.setItem(key, id);
        sessionStorage.setItem(key + ':at', String(Date.now()));
      }
      set(id);
      void record(code, page, id, false).catch(() => {});
    } catch {
      /* Tracking must never block a request. */
    }
  }, [code, page, record]);
  function open() {
    if (!token || seen.current) return;
    seen.current = true;
    void record(code, page, token, true).catch(() => {
      seen.current = false;
    });
  }
  return (
    <Context.Provider value={{ token, open }}>
      <header>
        <strong>{store}</strong>
        <h1>{alternate && token && token[0] >= '8' ? alternate : title}</h1>
        <p>{detail}</p>
      </header>
      {children}
    </Context.Provider>
  );
}
