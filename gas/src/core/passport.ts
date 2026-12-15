import { clean, isLetter, isNumber } from './text';

export function normalizePassport(s: string): string {
  return Array.from(clean(s).toUpperCase()).filter((c) => isLetter(c) || isNumber(c)).join('');
}

export function isPlausiblePassport(s: string): boolean {
  const chars = Array.from(s);
  return chars.length >= 6 && chars.length <= 12 && chars.some(isNumber) && chars.every((c) => c.charCodeAt(0) < 128);
}
