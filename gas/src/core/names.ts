import { clean, isLetter, lower, upper } from './text';

const PARTICLES = new Set(['von', 'van', 'de', 'der', 'den', 'du', 'da', 'di', 'la', 'le', 'zu', 'zum', 'zur', 'del', 'dos', 'das', 'ter']);

/** First character with its combining marks (a stand-in for Swift's grapheme clusters). */
function splitFirst(s: string): [string, string] {
  const chars = Array.from(s);
  if (chars.length === 0) return ['', ''];
  let i = 1;
  while (i < chars.length && /^\p{M}/u.test(chars[i])) i++;
  return [chars.slice(0, i).join(''), chars.slice(i).join('')];
}

function cap(s: string): string {
  const [f, rest] = splitFirst(s);
  return f === '' ? s : upper(f) + lower(rest);
}

/** Fixes ALL-CAPS / all-lower names; leaves deliberately mixed case (McDonald, DeLuca) untouched. */
export function normalizeName(s: string): string {
  const v = clean(s);
  const letters = Array.from(v).filter(isLetter).join('');
  if (letters === '') return v;
  const allUpper = letters === upper(letters);
  const allLower = letters === lower(letters);
  if (!allUpper && !allLower) return v;
  return v.split(' ').filter((w) => w !== '').map((w, i) => {
    if (i > 0 && PARTICLES.has(lower(w))) return lower(w);
    return w.split('-').map((part) => part.split("'").map(cap).join("'")).join('-');
  }).join(' ');
}
