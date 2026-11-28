/**
 * CSV output helpers shared by server exports and client-side downloads.
 * Pure functions (no Node APIs) so client components can import them.
 */

/**
 * One CSV cell. Strings that a spreadsheet would treat as a formula are prefixed
 * with `'` (formula-injection guard). Numbers are written as-is so negative values
 * stay numeric. Values are never coerced to numbers, so UPC leading zeros survive.
 */
export function csvCell(value: unknown): string {
  if (value == null) return "";
  if (typeof value === "number") return Number.isFinite(value) ? String(value) : "";
  let s = String(value);
  if (/^[=+\-@\t\r]/.test(s)) s = `'${s}`;
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

export function csvLine(values: unknown[]): string {
  return `${values.map(csvCell).join(",")}\r\n`;
}
