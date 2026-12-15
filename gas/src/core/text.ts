/**
 * Text helpers shared by the cleansing code. Port of `Text` in Sources/StudyToursCore/Logic/Cleansing.swift, plus the
 * few Swift string behaviors the port has to reproduce (context-free lower-casing, canonical equivalence,
 * `Character.isLetter` / `isNumber`).
 */

const INVISIBLE = new RegExp('[\\u202A-\\u202E\\u200B\\u200E\\u200F\\uFEFF]', 'g');
/** Unicode White_Space, which is what Swift's `Character.isWhitespace` tests (JS `\s` differs: it has U+FEFF, lacks U+0085). */
export const WHITESPACE = '\\t-\\r \\u0085\\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000';
const NBSP = new RegExp('\\u00A0', 'g');
const WS_RUN = new RegExp(`[${WHITESPACE}]+`, 'g');
const WS_ONE = new RegExp(`^[${WHITESPACE}]$`);

export const isWhitespaceChar = (c: string): boolean => WS_ONE.test(c);

/** Removes invisible direction marks / NBSP and collapses whitespace. */
export function clean(s: string): string {
  return s.replace(INVISIBLE, '').replace(NBSP, ' ').replace(WS_RUN, ' ').replace(/^ | $/g, '');
}

/** Swift's `lowercased()`: every character on its own, no final-sigma rule. */
export function lower(s: string): string {
  let out = '';
  for (const c of s) out += c.toLowerCase();
  return out;
}

export const upper = (s: string): string => s.toUpperCase();

/** Case- and diacritic-insensitive key (Foundation's `folding(options: [.caseInsensitive, .diacriticInsensitive])`). */
export function fold(s: string): string {
  let out = '';
  for (const c of clean(s).normalize('NFD')) {
    if (c === 'ı') { out += c; continue; } // dotless i keeps its identity
    out += c.toUpperCase().toLowerCase();
  }
  return out.replace(/ß/g, 'ss').replace(/\p{M}/gu, '').normalize('NFC');
}

/** Swift `String ==`: equal when canonically equivalent. */
export const canonEq = (a: string, b: string): boolean => a === b || a.normalize('NFC') === b.normalize('NFC');

/** Swift `String <` for the cases that matter here: by code point after NFC. */
export function compareStrings(a: string, b: string): number {
  const x = Array.from(a.normalize('NFC')), y = Array.from(b.normalize('NFC'));
  for (let i = 0; i < Math.min(x.length, y.length); i++) {
    const d = x[i].codePointAt(0)! - y[i].codePointAt(0)!;
    if (d !== 0) return d;
  }
  return x.length - y.length;
}

/** `Character.isLetter` (Unicode Alphabetic). */
export const isLetter = (c: string): boolean => /^\p{Alphabetic}/u.test(c);
/** `Character.isNumber` (any numeric character; the CJK numerals Swift also counts are not covered). */
export const isNumber = (c: string): boolean => /^\p{N}/u.test(c);

/** Swift's `trimmingCharacters(in: .whitespaces)`: Unicode Zs and tab only. */
export const trimBlanks = (s: string): string => s.replace(/^[\t\p{Zs}]+|[\t\p{Zs}]+$/gu, '');

/**
 * CSV text of a table (RFC 4180 quoting). Values that a spreadsheet would run as a formula get a leading apostrophe.
 * `separator` is "," or ";" (German spreadsheets expect ";").
 */
export function toCsv(rows: readonly (readonly string[])[], separator: ',' | ';' = ','): string {
  const cell = (v: string): string => {
    let s = v;
    if (/^[=@\t\r]/.test(s) || /^[+-][^0-9\s.,()+-]/.test(s)) s = `'${s}`;
    return /[",;\r\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  return rows.map((r) => r.map(cell).join(separator)).join('\r\n') + '\r\n';
}
