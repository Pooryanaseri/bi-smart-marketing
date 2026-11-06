import { industryOptions } from '@/lib/industry-kits.mjs';

/** The kinds of store as cards with an icon and a one-line description, grouped (signup). A plain radio group:
 *  works without script, by keyboard (arrow keys within the group) and with a screen reader. */
export function IndustryPicker({ name = 'industry', defaultValue }: { name?: string; defaultValue?: string }) {
  return (
    <fieldset className="ind-picker">
      <legend>صنف فروشگاه</legend>
      {industryOptions().map((g) => (
        <div key={g.group} className="ind-group">
          <div className="ind-group-title">{g.group}</div>
          <div className="ind-grid">
            {g.options.map((o) => (
              <label key={o.value} className="ind-card">
                <input type="radio" name={name} value={o.value} required defaultChecked={o.value === defaultValue} className="ind-radio" />
                <span className="ind-body">
                  <span className="ind-icon" aria-hidden>{o.icon}</span>
                  <span className="ind-text"><strong>{o.label}</strong><small>{o.hint}</small></span>
                </span>
              </label>
            ))}
          </div>
        </div>
      ))}
    </fieldset>
  );
}
