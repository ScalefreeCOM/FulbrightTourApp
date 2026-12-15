import { clean, isNumber } from './text';

/** Returns E.164-style "+<digits>" or null if implausible. Port of `Phone.normalize`. */
export function normalizePhone(s: string, defaultCode: string): string | null {
  const v = clean(s).split('(0)').join('');
  let digits = Array.from(v).filter((c) => isNumber(c) || c === '+').join('');
  if (digits.startsWith('00')) digits = '+' + digits.slice(2);
  else if (digits.startsWith('0')) digits = defaultCode + digits.slice(1);
  else if (!digits.startsWith('+')) digits = defaultCode + digits;
  const body = Array.from(digits).slice(1).filter(isNumber).join('');
  const n = Array.from(body).length;
  if (!digits.startsWith('+') || n < 8 || n > 15) return null;
  return '+' + body;
}
