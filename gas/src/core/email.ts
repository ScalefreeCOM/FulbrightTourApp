import { lower, trimBlanks } from './text';

export const FREEMAIL_DOMAINS = new Set(['gmail.com', 'googlemail.com', 'gmx.de', 'gmx.net', 'web.de', 'outlook.com',
  'outlook.de', 'hotmail.com', 'hotmail.de', 'yahoo.com', 'yahoo.de', 'icloud.com', 'me.com', 't-online.de', 'posteo.de',
  'proton.me', 'protonmail.com']);

// Swift matches this with ICU (NSString), where `$` also accepts one line terminator at the very end.
const EMAIL = new RegExp("^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}(?:\\r\\n|[\\n\\r\\u000B\\u000C\\u0085\\u2028\\u2029])?$");

export const isValidEmail = (s: string): boolean => EMAIL.test(s);

/** Extracts the bare address from `"Name" <a@b.c>`. */
export function addressFrom(header: string): string {
  const l = header.lastIndexOf('<'), r = header.lastIndexOf('>');
  if (l >= 0 && r >= 0 && l < r) return trimBlanks(lower(header.slice(l + 1, r)));
  return trimBlanks(lower(header));
}

/** All addresses in a To/Cc header; commas inside quotes are kept. */
export function addressesFrom(header: string): string[] {
  const parts: string[] = [];
  let current = '', quoted = false;
  for (const ch of header) {
    if (ch === '"') quoted = !quoted;
    if (ch === ',' && !quoted) { parts.push(current); current = ''; } else current += ch;
  }
  parts.push(current);
  return parts.map(addressFrom).filter(isValidEmail);
}

export function displayNameFrom(header: string): string {
  const l = header.lastIndexOf('<');
  if (l >= 0) {
    const n = trimBlanks(header.slice(0, l)).replace(/^"+|"+$/g, '');
    if (n !== '') return n;
  }
  return addressFrom(header);
}
