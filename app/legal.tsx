/** Who runs this installation (LEGAL_OPERATOR_NAME, LEGAL_CONTACT_EMAIL): the legal pages name them. */
export function operator() {
  const name = process.env.LEGAL_OPERATOR_NAME?.trim() || null;
  const email = process.env.LEGAL_CONTACT_EMAIL?.trim() || null;
  return { name, email, missing: !name || !email };
}

export function OperatorMissing() {
  return (
    <p className="notice danger-notice">
      نام و ایمیل ارائه‌دهنده این سرویس هنوز تنظیم نشده است (LEGAL_OPERATOR_NAME و LEGAL_CONTACT_EMAIL). پیش از پذیرفتن این متن، از ارائه‌دهنده بخواهید آن را کامل کند.
    </p>
  );
}

export function LegalPage({ title, updated, children }: { title: string; updated: string; children: React.ReactNode }) {
  return (
    <main className="shell legal">
      <header className="topbar"><div><h1>{title}</h1><div className="muted">آخرین تغییر: {updated}</div></div></header>
      <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12, maxInlineSize: 760 }}>{children}</div></div>
    </main>
  );
}
