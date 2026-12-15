import type { AgendaItem, AgendaKind, HostVisit } from './types';

/**
 * Keeps the tour's agenda in step with its host visits (Opportunities): every visit with a time that is not declined
 * is an agenda entry, confirmed ones as fixed, the others as tentative. Port of Logic/AgendaFromVisits.swift.
 * The web app stores no agenda of its own: the agenda is derived from the visits each time (`merge([], visits, …)`).
 *
 * Also holds the small time-zone helpers the agenda, the slides and the reports share (points in time are ISO
 * strings, days are "YYYY-MM-DD"; Apps Script has no local-time `Date`).
 */

// MARK: Time zone helpers

/** Used when the Script Property `timeZone` is not set. The tours run in central European time. */
export const DEFAULT_TIME_ZONE = 'Europe/Berlin';

export const WEEKDAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
export const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

export interface Wall { year: number; month: number; day: number; hour: number; minute: number; second: number; weekday: number }

const formats = new Map<string, Intl.DateTimeFormat>();
function formatter(tz: string): Intl.DateTimeFormat {
  let f = formats.get(tz);
  if (!f) {
    f = new Intl.DateTimeFormat('en-GB', { timeZone: tz, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' });
    formats.set(tz, f);
  }
  return f;
}

/** Wall-clock parts of a point in time in the given zone. */
export function wallOf(iso: string, tz: string): Wall {
  const parts: Record<string, number> = {};
  for (const p of formatter(tz).formatToParts(new Date(iso))) if (p.type !== 'literal') parts[p.type] = Number(p.value);
  const hour = parts.hour === 24 ? 0 : parts.hour;
  return { year: parts.year, month: parts.month, day: parts.day, hour, minute: parts.minute, second: parts.second, weekday: new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay() };
}

const pad = (n: number): string => String(n).padStart(2, '0');

/** "YYYY-MM-DD" of a point in time in the zone. */
export function dayOf(iso: string, tz: string): string {
  const w = wallOf(iso, tz);
  return `${w.year}-${pad(w.month)}-${pad(w.day)}`;
}

/** The point in time (ISO, UTC) at which the wall clock in `tz` shows `day` and `time` ("HH:mm" or "HH:mm:ss"). */
export function wallToIso(day: string, time: string, tz: string): string {
  const [y, mo, d] = day.split('-').map(Number);
  const [h, mi, s] = time.split(':').map(Number);
  const asUtc = Date.UTC(y, mo - 1, d, h, mi, s || 0);
  let guess = asUtc;
  for (let i = 0; i < 2; i++) {
    const w = wallOf(new Date(guess).toISOString(), tz);
    guess -= Date.UTC(w.year, w.month - 1, w.day, w.hour, w.minute, w.second) - asUtc;
  }
  return normalizeIso(new Date(guess).toISOString()) as string;
}

/** ISO 8601 UTC without milliseconds; Salesforce's "+0000" offsets are understood. Empty text → undefined. */
export function normalizeIso(s: string | null | undefined): string | undefined {
  if (!s) return undefined;
  const t = Date.parse(s.replace(/([+-]\d{2})(\d{2})$/, '$1:$2'));
  return Number.isNaN(t) ? undefined : new Date(t).toISOString().replace(/\.\d{3}Z$/, 'Z');
}

export function addDays(day: string, n: number): string {
  const [y, m, d] = day.split('-').map(Number);
  const t = new Date(Date.UTC(y, m - 1, d + n));
  return `${t.getUTCFullYear()}-${pad(t.getUTCMonth() + 1)}-${pad(t.getUTCDate())}`;
}

/** Whole days from `a` to `b` (both "YYYY-MM-DD"). */
export function daysBetween(a: string, b: string): number {
  const [y1, m1, d1] = a.split('-').map(Number);
  const [y2, m2, d2] = b.split('-').map(Number);
  return Math.round((Date.UTC(y2, m2 - 1, d2) - Date.UTC(y1, m1 - 1, d1)) / 86400000);
}

export function wallOfDay(day: string): Wall {
  const [y, m, d] = day.split('-').map(Number);
  return { year: y, month: m, day: d, hour: 0, minute: 0, second: 0, weekday: new Date(Date.UTC(y, m - 1, d)).getUTCDay() };
}

/** Tiny pattern formatter (English): EEEE EEE d MMMM MMM M yyyy HH mm. Other characters stay. */
export function formatWall(w: Wall, pattern: string): string {
  return pattern.replace(/EEEE|EEE|MMMM|MMM|yyyy|HH|mm|d|M/g, (t) => {
    switch (t) {
      case 'EEEE': return WEEKDAYS[w.weekday];
      case 'EEE': return WEEKDAYS[w.weekday].slice(0, 3);
      case 'MMMM': return MONTHS[w.month - 1];
      case 'MMM': return MONTHS[w.month - 1].slice(0, 3);
      case 'yyyy': return String(w.year);
      case 'HH': return pad(w.hour);
      case 'mm': return pad(w.minute);
      case 'd': return String(w.day);
      default: return String(w.month);
    }
  });
}

export const formatIso = (iso: string, tz: string, pattern: string): string => formatWall(wallOf(iso, tz), pattern);
export const formatDay = (day: string, pattern: string): string => formatWall(wallOfDay(day), pattern);

// MARK: Agenda from visits

export interface VisitStages { confirmed: string; declined: string }

export const isConfirmed = (v: HostVisit, s: VisitStages): boolean => v.stage === s.confirmed;
export const isDeclined = (v: HostVisit, s: VisitStages): boolean => v.stage === s.declined;

/** Agenda entry for a visit: time, address and speakers; null without a time. */
export function agendaItemOf(v: HostVisit): AgendaItem | null {
  if (!v.visitStart) return null;
  const end = v.visitEnd ?? new Date(Date.parse(v.visitStart) + 5400 * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
  return {
    title: v.organization === '' ? v.name : v.organization,
    kind: 'Host visit', start: v.visitStart, end, location: v.location,
    details: v.speakers.length === 0 ? '' : 'Speakers: ' + v.speakers.join('; '),
    publicItem: true,
  };
}

const escapeRegExp = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

/** Title for the agenda: the Opportunity name without the trailing city and year, otherwise the organization. */
export function agendaTitle(v: HostVisit, city: string): string {
  let n = v.name.trim();
  n = n.replace(/[,\s]+(19|20)\d{2}$/, '');
  if (city) n = n.replace(new RegExp(`[,\\s]+${escapeRegExp(city)}$`, 'i'), '');
  n = n.replace(/^[ ,–-]+|[ ,–-]+$/g, '');
  return n === '' ? (v.organization === '' ? v.name : v.organization) : n;
}

/** Restaurants and dinners are meals, guided tours city tours; everything else a host visit. */
export function agendaKind(title: string): AgendaKind {
  const t = title.toLowerCase();
  const has = (words: string[]) => words.some((w) => t.includes(w));
  if (has(['dinner', 'lunch', 'breakfast', 'restaurant', 'stammtisch'])) return 'Restaurant';
  if (has(['guided tour', 'city tour', 'walking tour'])) return 'City tour';
  if (has(['kickoff', 'kick-off', 'briefing', 'debriefing'])) return 'Team meeting';
  return 'Host visit';
}

export interface MergeResult {
  agenda: AgendaItem[];
  /** Entries whose visit was declined, deleted or lost its time: their calendar events must be removed. */
  removed: AgendaItem[];
  added: number;
  updated: number;
}

export function mergeAgenda(agenda: AgendaItem[], visits: HostVisit[], city: string, stages: VisitStages, tz: string = DEFAULT_TIME_ZONE): MergeResult {
  const out = agenda.map((a) => ({ ...a }));
  const r: MergeResult = { agenda: [], removed: [], added: 0, updated: 0 };
  const keep = new Set<string>();
  for (const v of visits) {
    if (isDeclined(v, stages)) continue;
    const item = agendaItemOf(v);
    if (!item) continue;
    const title = agendaTitle(v, city);
    item.title = title;
    item.kind = agendaKind(title);
    item.opportunityId = v.id;
    item.tentative = !isConfirmed(v, stages);
    keep.add(v.id);
    // the linked entry, or an older unlinked one for the same organization on the same day
    let index = out.findIndex((e) => e.opportunityId === v.id);
    if (index < 0) {
      index = out.findIndex((e) => e.opportunityId === undefined && e.kind === 'Host visit' && dayOf(e.start, tz) === dayOf(item.start, tz)
        && (e.title === title || e.title === v.organization));
    }
    if (index >= 0) {
      const e = out[index];
      const before = JSON.stringify([e.title, e.kind, e.start, e.end, e.location, e.details, e.opportunityId, !!e.tentative]);
      e.title = item.title; e.kind = item.kind; e.start = item.start; e.end = item.end;
      e.location = item.location; e.details = item.details;
      e.opportunityId = item.opportunityId; e.tentative = item.tentative;
      if (JSON.stringify([e.title, e.kind, e.start, e.end, e.location, e.details, e.opportunityId, !!e.tentative]) !== before) r.updated += 1;
    } else {
      out.push(item); r.added += 1;
    }
  }
  const gone = (e: AgendaItem) => e.opportunityId !== undefined && !keep.has(e.opportunityId);
  r.removed = out.filter(gone);
  r.agenda = out.filter((e) => !gone(e)).sort((a, b) => Date.parse(a.start) - Date.parse(b.start));
  return r;
}

/** The "Host visit" entries of a list, plus the visits that are not yet on it for lack of a time. */
export function visitsWithoutTime(visits: HostVisit[], stages: VisitStages): number {
  return visits.filter((v) => !isDeclined(v, stages) && !v.visitStart).length;
}
