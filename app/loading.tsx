/** Shown at once while a page is being prepared on the server (every page, every tap in the menu): the frame stays,
 *  the content area shows where the cards will land, so a slow report never looks like a frozen app. */
export default function Loading() {
  return (
    <main className="shell" aria-busy="true" aria-live="polite">
      <p className="sr-only">در حال آماده کردن صفحه…</p>
      <div className="skeleton skeleton-title" />
      <div className="skeleton skeleton-line" />
      <div className="skeleton-grid">
        <div className="skeleton skeleton-card" />
        <div className="skeleton skeleton-card" />
      </div>
      <div className="skeleton skeleton-block" />
      <div className="skeleton skeleton-block" />
    </main>
  );
}
