import { clean, isWhitespaceChar } from './text';

/**
 * Date reading, a faithful port of `Dates` in Sources/StudyToursCore/Logic/Cleansing.swift.
 *
 * The Swift code tries a list of `DateFormatter` formats, first with the locale en_US_POSIX and then with de_DE.
 * Apple's formatter is far more tolerant than the format strings suggest, and the desktop app inherits that, so this
 * file reproduces the observed behavior (checked against macOS, see test-fixtures/cleansing.json and
 * test/cleansing.test.ts):
 *  - the separators . , - / and spaces stand in for each other; a pattern separator consumes a run of them and stops at
 *    the first character that equals the pattern's own separator;
 *  - number fields take any number of digits (also non-ASCII digits); `yyyy` therefore accepts "90" as the year 90;
 *    only the real range checks apply (month 1-12, day valid in that month, year >= 1);
 *  - a month field written `MM`/`M` also accepts month names; names are matched case-insensitively, with or without the
 *    final period of an abbreviation;
 *  - the format `dd.MM.yy` is only reached for the year "00" (every other two-digit year is read by an earlier format as
 *    the year 90, 05 etc. A.D.), which then becomes 2000.
 * Days are plain calendar days ("UTC days"), the same as the Swift code which parses to UTC midnight.
 */

export interface Day { y: number; m: number; d: number }

// MARK: Calendar arithmetic
// Julian day numbers in the calendar of the Apple formatter: Julian before the reform of 1582-10-15, Gregorian after.

const EPOCH_JDN = 2440588; // 1970-01-01
const REFORM_JDN = 2299161; // 1582-10-15

function toJdn(day: Day): number {
  const a = Math.floor((14 - day.m) / 12);
  const y = day.y + 4800 - a;
  const m = day.m + 12 * a - 3;
  const base = day.d + Math.floor((153 * m + 2) / 5) + 365 * y + Math.floor(y / 4);
  const gregorian = base - Math.floor(y / 100) + Math.floor(y / 400) - 32045;
  return gregorian >= REFORM_JDN ? gregorian : base - 32083;
}

function fromJdn(j: number): Day {
  let f = j + 1401;
  if (j >= REFORM_JDN) f += Math.floor((Math.floor((4 * j + 274277) / 146097) * 3) / 4) - 38;
  const e = 4 * f + 3;
  const g = Math.floor((((e % 1461) + 1461) % 1461) / 4);
  const h = 5 * g + 2;
  const d = Math.floor((h % 153) / 5) + 1;
  const m = ((Math.floor(h / 153) + 2) % 12) + 1;
  const y = Math.floor(e / 1461) - 4716 + Math.floor((12 + 2 - m) / 12);
  return { y, m, d };
}

/** Days since 1970-01-01. */
export const dayNumber = (day: Day): number => toJdn(day) - EPOCH_JDN;
export const fromDayNumber = (n: number): Day => fromJdn(n + EPOCH_JDN);

export const addDays = (day: Day, n: number): Day => fromDayNumber(dayNumber(day) + n);
export const dayOfDate = (d: Date): Day => ({ y: d.getUTCFullYear(), m: d.getUTCMonth() + 1, d: d.getUTCDate() });
export const compareDays = (a: Day, b: Day): number => dayNumber(a) - dayNumber(b);

/** Julian leap rule up to 1582, Gregorian after (what the Apple formatter validates against). */
function isLeap(y: number): boolean {
  return y < 1583 ? y % 4 === 0 : (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0;
}
function daysInMonth(y: number, m: number): number {
  return m === 2 ? (isLeap(y) ? 29 : 28) : [4, 6, 9, 11].includes(m) ? 30 : 31;
}

/** "YYYY-MM-DD" (at least four year digits). */
export function iso(day: Day): string {
  const p = (n: number, w: number) => String(n).padStart(w, '0');
  return `${p(day.y, 4)}-${p(day.m, 2)}-${p(day.d, 2)}`;
}

// MARK: Formats

/** Largest year the Apple formatter accepts. */
const MAX_YEAR = 144683;

const FORMATS = ['yyyy-MM-dd', 'dd.MM.yyyy', 'd.M.yyyy', 'dd/MM/yyyy', 'd/M/yyyy', 'dd-MM-yyyy',
  'yyyy/MM/dd', 'dd.MM.yy', 'd MMMM yyyy', 'd MMM yyyy', 'MMMM d, yyyy', "yyyy-MM-dd'T'HH:mm:ss.SSSZ"];

type Token =
  | { k: 'num'; f: 'y' | 'M' | 'd' | 'H' | 'm' | 's' | 'S'; n: number }
  | { k: 'name' }
  | { k: 'lit'; t: string }
  | { k: 'tz' };

function tokenize(format: string): Token[] {
  const out: Token[] = [];
  let i = 0;
  while (i < format.length) {
    const c = format[i];
    if (c === "'") {
      const j = format.indexOf("'", i + 1);
      out.push({ k: 'lit', t: format.slice(i + 1, j) });
      i = j + 1;
    } else if (/[A-Za-z]/.test(c)) {
      let j = i;
      while (format[j] === c) j++;
      const n = j - i;
      if (c === 'Z') out.push({ k: 'tz' });
      else if (c === 'M' && n >= 3) out.push({ k: 'name' });
      else out.push({ k: 'num', f: c as 'y', n });
      i = j;
    } else {
      let j = i;
      while (j < format.length && !/[A-Za-z']/.test(format[j])) j++;
      out.push({ k: 'lit', t: format.slice(i, j) });
      i = j;
    }
  }
  return out;
}
const TOKENS = FORMATS.map((f) => {
  const tokens = tokenize(f);
  // the "." in front of the fractional seconds is not a date separator
  tokens.forEach((t, i) => { const n = tokens[i + 1]; if (t.k === 'lit' && t.t === '.' && n && n.k === 'num' && n.f === 'S') t.t = '.frac'; });
  return tokens;
});

const MONTHS = {
  en: {
    full: ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'],
    abbr: ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'],
  },
  de: {
    full: ['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'],
    abbr: ['Jan.', 'Feb.', 'März', 'Apr.', 'Mai', 'Juni', 'Juli', 'Aug.', 'Sept.', 'Okt.', 'Nov.', 'Dez.'],
  },
} as const;

type Locale = keyof typeof MONTHS;

/** Names (lower case) with their month, the abbreviations also without their final period. */
function nameTable(loc: Locale): [string, number][] {
  const out: [string, number][] = [];
  for (const list of [MONTHS[loc].full, MONTHS[loc].abbr]) {
    list.forEach((n, i) => {
      const l = n.toLowerCase();
      out.push([l, i + 1]);
      if (l.endsWith('.')) out.push([l.slice(0, -1), i + 1]);
    });
  }
  return out.sort((a, b) => b[0].length - a[0].length);
}
const NAME_TABLES: Record<Locale, [string, number][]> = { en: nameTable('en'), de: nameTable('de') };

// MARK: Matching

interface Parsed { y: number; m: number; d: number; H: number; min: number; s: number; offsetMin: number; twoDigitYear: number | null }

/** Value of one Unicode decimal digit (ICU accepts any script), or -1. */
function digitValue(c: string): number {
  if (c >= '0' && c <= '9') return c.charCodeAt(0) - 48;
  if (!/^\p{Nd}$/u.test(c)) return -1;
  let start = c.codePointAt(0)!;
  while (/^\p{Nd}$/u.test(String.fromCodePoint(start - 1))) start--;
  return (c.codePointAt(0)! - start) % 10;
}

const isSeparator = (c: string): boolean => c === '.' || c === ',' || c === '-' || c === '/' || isWhitespaceChar(c);

const isTimeSeparator = (c: string): boolean => c === ':' || c === '.' || c === '-' || isWhitespaceChar(c);

class Matcher {
  chars: string[];
  pos = 0;
  constructor(text: string, private loc: Locale) { this.chars = Array.from(text); }

  private ws(): boolean { return this.pos < this.chars.length && isWhitespaceChar(this.chars[this.pos]); }
  skipWs(): void { while (this.ws()) this.pos++; }
  get atEnd(): boolean { return this.pos >= this.chars.length; }

  /** Digits at the current position (after blanks): their value and count, or null. */
  digits(): { value: number; count: number } | null {
    this.skipWs();
    let value = 0, count = 0, p = this.pos;
    while (p < this.chars.length) {
      const v = digitValue(this.chars[p]);
      if (v < 0) break;
      value = value * 10 + v; count++; p++;
      if (count > 9) return null;
    }
    if (count === 0) return null;
    // the number parser also reads an exponent: "1e3" is 1000
    let exp: RegExpExecArray | null = null;
    if (p < this.chars.length && (this.chars[p] === 'e' || this.chars[p] === 'E')) {
      exp = /^[eE]([+-]?[0-9]+)/.exec(this.chars.slice(p, p + 8).join(''));
    }
    if (exp) {
      const e = Number(exp[1]);
      if (e < 0 || e > 9 || value * 10 ** e > 999999999) return null;
      value *= 10 ** e;
      p += exp[0].length;
    }
    this.pos = p;
    return { value, count };
  }

  monthName(): number | null {
    this.skipWs();
    const rest = this.chars.slice(this.pos).join('').toLowerCase();
    for (const [name, month] of NAME_TABLES[this.loc]) {
      if (rest.startsWith(name)) { this.pos += Array.from(name).length; return month; }
    }
    return null;
  }

  /**
   * A pattern literal. The date separators behave like Apple's formatter (found by testing, see the file header): when the
   * text starts with the literal itself, exactly that one character is consumed; when it starts with any other
   * separator or blank, the whole run of separators is consumed.
   */
  literal(t: string): boolean {
    const first = t[0];
    if (t === '.' || t === '/' || t === '-' || t === ', ') {
      const c = this.chars[this.pos];
      if (c === undefined) return false;
      if (c === first) {
        this.pos++;
        if (t === ', ') { const s = this.pos; this.skipWs(); if (this.pos === s) return false; }
        return true;
      }
      if (!isSeparator(c)) return false;
      while (this.pos < this.chars.length && isSeparator(this.chars[this.pos])) this.pos++;
      return true;
    }
    if (t === ':') {
      const c = this.chars[this.pos];
      if (c === ':') { this.pos++; return true; }
      if (c === undefined || !isTimeSeparator(c)) return false;
      while (this.pos < this.chars.length && isTimeSeparator(this.chars[this.pos])) this.pos++;
      return true;
    }
    if (t === '.frac') {
      if (this.chars[this.pos] !== '.') return false;
      this.pos++;
      return true;
    }
    if (t === ' ') {
      const start = this.pos;
      this.skipWs();
      return this.pos > start;
    }
    // any other literal ("T") must be there exactly
    for (const c of Array.from(t)) {
      if (this.chars[this.pos] !== c) return false;
      this.pos++;
    }
    return true;
  }

  timeZone(): number | null {
    this.skipWs();
    const rest = this.chars.slice(this.pos).join('');
    let m = /^(?:Z|UTC|GMT)(?![A-Za-z])/i.exec(rest);
    let consumed = 0;
    let offset = 0;
    if (m) { consumed = m[0].length; }
    const sign = /^(?:(?:UTC|GMT))?([+-])(\d{1,2})(?::?(\d{2}))?/i.exec(rest);
    if (sign) {
      const h = Number(sign[2]), mi = sign[3] ? Number(sign[3]) : 0;
      if (h > 23 || mi > 59) return null;
      offset = (sign[1] === '-' ? -1 : 1) * (h * 60 + mi);
      consumed = sign[0].length;
    } else if (!m) return null;
    this.pos += consumed;
    return offset;
  }
}

function matchFormat(text: string, tokens: Token[], loc: Locale): Parsed | null {
  const mt = new Matcher(text, loc);
  const r: Parsed = { y: 0, m: 0, d: 0, H: 0, min: 0, s: 0, offsetMin: 0, twoDigitYear: null };
  for (const t of tokens) {
    if (t.k === 'lit') { if (!mt.literal(t.t)) return null; continue; }
    if (t.k === 'name') { const m = mt.monthName(); if (m === null) return null; r.m = m; continue; }
    if (t.k === 'tz') { const o = mt.timeZone(); if (o === null) return null; r.offsetMin = o; continue; }
    if (t.f === 'M' && t.n <= 2) {
      const dg = mt.digits();
      if (dg) r.m = dg.value;
      else { const m = mt.monthName(); if (m === null) return null; r.m = m; }
      continue;
    }
    const dg = mt.digits();
    if (!dg) return null;
    switch (t.f) {
      case 'y':
        if (t.n === 2 && dg.count === 2) { r.twoDigitYear = dg.value; r.y = dg.value; } else r.y = dg.value;
        break;
      case 'M': r.m = dg.value; break;
      case 'd': r.d = dg.value; break;
      case 'H': if (dg.value > 23) return null; r.H = dg.value; break;
      case 'm': if (dg.value > 59) return null; r.min = dg.value; break;
      case 's': if (dg.value > 59) return null; r.s = dg.value; break;
      case 'S': break;
    }
  }
  mt.skipWs();
  return mt.atEnd ? r : null;
}

/** Resolves the two-digit year like ICU (window starting 80 years before now), then the Swift rule "not after now". */
function resolveTwoDigitYear(r: Parsed, nowMs: number): number {
  const now = new Date(nowMs);
  const startYear = now.getUTCFullYear() - 80;
  const yy = r.twoDigitYear!;
  let year = Math.floor(startYear / 100) * 100 + yy + (yy < startYear % 100 ? 100 : 0);
  if (yy === startYear % 100) {
    const startMs = Date.UTC(2000, now.getUTCMonth(), now.getUTCDate(), now.getUTCHours(), now.getUTCMinutes(), now.getUTCSeconds(), now.getUTCMilliseconds());
    const candidate = Date.UTC(2000, r.m - 1, r.d);
    if (candidate < startMs) year += 100;
  }
  return year;
}

function utcMs(y: number, m: number, d: number): number {
  const t = new Date(0);
  t.setUTCFullYear(y, m - 1, d);
  return t.getTime();
}

/**
 * Reads a date in any of the supported spellings, or null. `now` only matters for two-digit years.
 * Port of `Dates.parse`.
 */
export function parseDate(s: string, now: Date = new Date()): Day | null {
  const v = clean(s);
  if (v === '') return null;
  for (const loc of ['en', 'de'] as Locale[]) {
    for (let i = 0; i < FORMATS.length; i++) {
      const r = matchFormat(v, TOKENS[i], loc);
      if (!r) continue;
      let year = r.y;
      const twoDigit = r.twoDigitYear !== null;
      if (twoDigit) year = resolveTwoDigitYear(r, now.getTime());
      // range checks of the non-lenient formatter
      if (year < 1 || year > MAX_YEAR || r.m < 1 || r.m > 12 || r.d < 1 || r.d > daysInMonth(year, r.m)) continue;
      let day: Day = { y: year, m: r.m, d: r.d }; // 5-14 October 1582 (skipped by the reform) read on as 15-24 October, like the formatter
      const seconds = dayNumber(day) * 86400 + r.H * 3600 + r.min * 60 + r.s - r.offsetMin * 60;
      day = fromDayNumber(Math.floor(seconds / 86400));
      if (twoDigit && utcMs(day.y, day.m, day.d) > now.getTime()) {
        const back = { y: day.y - 100, m: day.m, d: day.d };
        if (back.m === 2 && back.d === 29 && !isLeap(back.y)) back.d = 28;
        return back;
      }
      return day;
    }
  }
  return null;
}

export const isoDate = (s: string, now?: Date): string | null => {
  const d = parseDate(s, now);
  return d ? iso(d) : null;
};

/** dd.MM.yyyy: the format most officials expect in their lists; the text itself if it is not a date. */
export function displayDate(s: string): string {
  const d = parseDate(s);
  if (!d) return s;
  const p = (n: number, w: number) => String(n).padStart(w, '0');
  return `${p(d.d, 2)}.${p(d.m, 2)}.${p(d.y, 4)}`;
}

/** Completed years from `from` to `to` (negative when `to` is earlier), like Calendar's year difference. */
export function yearsBetween(from: Day, to: Day): number {
  const sign = compareDays(from, to) <= 0 ? 1 : -1;
  const a = sign === 1 ? from : to, b = sign === 1 ? to : from;
  let years = b.y - a.y;
  const anniversary = (y: number): number => dayNumber({ y, m: a.m, d: Math.min(a.d, daysInMonth(y, a.m)) });
  if (years > 0 && anniversary(a.y + years) > dayNumber(b)) years--;
  return sign * years;
}
