import type { AgendaItem } from './types';
import { DEFAULT_TIME_ZONE, daysBetween, dayOf, formatDay, formatIso, addDays, wallOfDay, formatWall } from './agendaFromVisits';

/**
 * Fills the agenda presentation (a copy of the Google Slides template) from the tour's public agenda entries.
 * Port of Logic/AgendaSlides.swift; the requests are Slides API `batchUpdate` requests.
 *
 * Placeholders in the template:
 * - anywhere: `{{tour}}`, `{{city}}`, `{{dates}}`, `{{shortdates}}` ("9/30 – 10/2 2026"), `{{start}}`, `{{end}}`,
 *   `{{year}}`, `{{daycount}}` ("three"); in capitals (`{{CITY}}` …) for the value in capitals; `{{day1}}` … `{{day7}}`
 *   for the tour's days ("WEDNESDAY • 9/30 2026", empty after the last day)
 * - a one-page agenda (flyer), any number of days: the text box with the line `{{agenda.time}} {{agenda.title}}` gets
 *   every tour day as a header (formatted like `{{agenda.day}}`) and below it one line per public entry
 * - the entry slide (the first slide containing `{{title}}`) is duplicated once per public agenda entry and filled with
 *   `{{title}}`, `{{date}}`, `{{time}}`, `{{address}}`, `{{speakers}}`, `{{details}}`; the original is removed.
 */

export interface SlideTour { name: string; city: string; start: string; end: string; agenda: AgendaItem[] }

export interface SlideEntry { title: string; date: string; time: string; address: string; speakers: string; details: string }

type Json = Record<string, any>;

export const ENTRY_MARKER = '{{title}}';
export const MAX_DAYS = 7;
export const DAY_MARKER = '{{agenda.day}}';
export const TIME_MARKER = '{{agenda.time}}';
export const LINE_MARKER = '{{agenda.title}}';

const publicSorted = (items: AgendaItem[]): AgendaItem[] => items.filter((i) => i.publicItem).sort((a, b) => Date.parse(a.start) - Date.parse(b.start));

/** Public agenda entries in date order, formatted for the slides. Speakers come from "Speakers: a; b" in the details. */
export function slideEntries(items: AgendaItem[], tz: string = DEFAULT_TIME_ZONE): SlideEntry[] {
  return publicSorted(items).map((i) => {
    let speakers = '';
    let details = i.details.trim();
    if (details.startsWith('Speakers:')) {
      const nl = details.indexOf('\n');
      const first = nl < 0 ? details : details.slice(0, nl);
      speakers = first.slice('Speakers:'.length).split(';').map((s) => s.trim()).filter(Boolean).join('\n');
      details = nl < 0 ? '' : details.slice(nl + 1).trim();
    }
    return {
      title: i.title, date: formatIso(i.start, tz, 'EEEE, d MMMM yyyy'),
      time: `${formatIso(i.start, tz, 'HH:mm')} – ${formatIso(i.end, tz, 'HH:mm')}`,
      address: i.location, speakers, details,
    };
  });
}

export function dayCount(tour: SlideTour): number {
  return Math.max(1, daysBetween(tour.start, tour.end) + 1);
}

/** Tour-wide placeholders. */
export function slideGlobals(tour: SlideTour): Record<string, string> {
  const s = wallOfDay(tour.start), e = wallOfDay(tour.end);
  const sameYear = s.year === e.year;
  const sameMonth = sameYear && s.month === e.month;
  const from = formatWall(s, sameMonth ? 'd' : sameYear ? 'd MMMM' : 'd MMMM yyyy');
  const to = formatWall(e, 'd MMMM yyyy');
  const md = (w: typeof s) => formatWall(w, 'M/d');
  const y = (w: typeof s) => formatWall(w, 'yyyy');
  const short = sameYear ? `${md(s)} – ${md(e)} ${y(e)}` : `${md(s)} ${y(s)} – ${md(e)} ${y(e)}`;
  const full = (w: typeof s) => formatWall(w, 'd MMMM yyyy');
  const g: Record<string, string> = {
    '{{tour}}': tour.name, '{{city}}': tour.city, '{{dates}}': `${from} – ${to}`, '{{shortdates}}': short,
    '{{start}}': full(s), '{{end}}': full(e), '{{year}}': y(s),
  };
  const days = dayCount(tour);
  for (let n = 1; n <= MAX_DAYS; n++) {
    const w = wallOfDay(addDays(tour.start, n - 1));
    g[`{{day${n}}}`] = n <= days ? `${formatWall(w, 'EEEE').toUpperCase()} • ${md(w)} ${y(w)}` : '';
  }
  const words = ['one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];
  g['{{daycount}}'] = days <= words.length ? words[days - 1] : String(days);
  // capitals: {{CITY}} → "BRUSSELS"
  for (const [k, v] of Object.entries({ ...g })) if (!k.startsWith('{{day')) g[k.toUpperCase()] = v.toUpperCase();
  return g;
}

/** Public entries per tour day (1 = first day): "08:30 – 09:15" and the title. */
export function entriesByDay(tour: SlideTour, tz: string = DEFAULT_TIME_ZONE): Record<number, { time: string; title: string }[]> {
  const out: Record<number, { time: string; title: string }[]> = {};
  for (const i of publicSorted(tour.agenda)) {
    const n = daysBetween(tour.start, dayOf(i.start, tz)) + 1;
    if (n < 1) continue;
    (out[n] ??= []).push({ time: `${formatIso(i.start, tz, 'HH:mm')} – ${formatIso(i.end, tz, 'HH:mm')}`, title: i.title });
  }
  return out;
}

export function slideDays(tour: SlideTour, tz: string = DEFAULT_TIME_ZONE): { header: string; lines: { time: string; title: string }[] }[] {
  const g = slideGlobals(tour), by = entriesByDay(tour, tz);
  return Array.from({ length: dayCount(tour) }, (_, i) => ({ header: g[`{{day${i + 1}}}`] ?? '', lines: by[i + 1] ?? [] }));
}

// MARK: Reading the template

function shapes(presentation: Json): Json[] {
  const out: Json[] = [];
  const walk = (elements: Json[]) => {
    for (const e of elements) {
      if (e.shape) out.push(e);
      const children = e.elementGroup?.children as Json[] | undefined;
      if (children) walk(children);
    }
  };
  for (const slide of (presentation.slides as Json[] | undefined) ?? []) walk((slide.pageElements as Json[] | undefined) ?? []);
  return out;
}

const textElements = (shape: Json): Json[] => (shape.shape?.text?.textElements as Json[] | undefined) ?? [];
const textOf = (elements: Json[]): string => elements.map((e) => (typeof e.textRun?.content === 'string' ? e.textRun.content : '')).join('');

/** Style of the text run containing `marker`, and the paragraph style of its paragraph. */
function styles(elements: Json[], marker: string): { run: Json; paragraph: Json } {
  let paragraph: Json = {};
  for (const e of elements) {
    if (e.paragraphMarker) paragraph = e.paragraphMarker.style ?? {};
    if (e.textRun && String(e.textRun.content ?? '').includes(marker)) return { run: e.textRun.style ?? {}, paragraph };
  }
  return { run: {}, paragraph: {} };
}

export interface AgendaBox {
  objectId: string;
  timeStyle: Json;
  titleStyle: Json;
  lineParagraph: Json;
  separator: string;
  dayBoxId?: string;
  dayStyle: Json;
  dayParagraph: Json;
  /** The agenda box moved up to where the day-header box was (the header box is removed). */
  transform?: Json;
}

export function agendaBoxIn(presentation: Json): AgendaBox | null {
  const all = shapes(presentation);
  const line = all.find((s) => { const t = textOf(textElements(s)); return t.includes(TIME_MARKER) && t.includes(LINE_MARKER); });
  if (!line || typeof line.objectId !== 'string') return null;
  const id = line.objectId as string;
  const els = textElements(line), t = textOf(els);
  const a = t.indexOf(TIME_MARKER);
  const b = a < 0 ? -1 : t.indexOf(LINE_MARKER, a + TIME_MARKER.length);
  const between = a >= 0 && b >= 0 ? t.slice(a + TIME_MARKER.length, b) : ' ';
  const time = styles(els, TIME_MARKER), title = styles(els, LINE_MARKER);
  const dayShape = all.find((s) => textOf(textElements(s)).includes(DAY_MARKER));
  const day = dayShape ? styles(textElements(dayShape), DAY_MARKER) : { run: title.run, paragraph: title.paragraph };
  const box: AgendaBox = {
    objectId: id, timeStyle: time.run, titleStyle: title.run, lineParagraph: title.paragraph, separator: between,
    dayBoxId: dayShape && dayShape.objectId !== id ? (dayShape.objectId as string) : undefined,
    dayStyle: day.run, dayParagraph: day.paragraph,
  };
  if (box.dayBoxId && line.transform) {
    const dayY = dayShape?.transform?.translateY;
    const y = line.transform.translateY;
    if (typeof dayY === 'number' && typeof y === 'number' && dayY < y && dayShape?.transform?.unit === line.transform.unit) {
      box.transform = { ...line.transform, translateY: dayY };
    }
  }
  return box;
}

const PARAGRAPH_KEYS = ['alignment', 'lineSpacing', 'spaceAbove', 'spaceBelow', 'indentStart', 'indentFirstLine', 'indentEnd'];

function pick(o: Json, keys: (k: string) => boolean): Json {
  const out: Json = {};
  for (const [k, v] of Object.entries(o)) if (keys(k)) out[k] = v;
  return out;
}

/** Every tour day and its public entries into the agenda box, each part in the formatting of its placeholder. */
export function agendaRequests(box: AgendaBox, days: { header: string; lines: { time: string; title: string }[] }[]): Json[] {
  const r: Json[] = [{ deleteText: { objectId: box.objectId, textRange: { type: 'ALL' } } }];
  if (box.dayBoxId) r.push({ deleteObject: { objectId: box.dayBoxId } });
  if (box.transform) r.push({ updatePageElementTransform: { objectId: box.objectId, applyMode: 'ABSOLUTE', transform: box.transform } });
  const paragraphs: { text: string; parts: [number, number, Json][]; paragraph: Json }[] = [];
  for (const d of days) {
    paragraphs.push({ text: d.header, parts: [[0, d.header.length, box.dayStyle]], paragraph: box.dayParagraph });
    for (const l of d.lines) {
      const t = l.time.length, sep = box.separator.length;   // Slides counts UTF-16 code units, like JS strings
      paragraphs.push({ text: `${l.time}${box.separator}${l.title}`, parts: [[0, t, box.timeStyle], [t + sep, l.title.length, box.titleStyle]], paragraph: box.lineParagraph });
    }
  }
  if (paragraphs.length === 0) return r;
  r.push({ insertText: { objectId: box.objectId, insertionIndex: 0, text: paragraphs.map((p) => p.text).join('\n') } });
  let index = 0;
  for (const p of paragraphs) {
    const length = p.text.length;
    const ps = pick(p.paragraph, (k) => PARAGRAPH_KEYS.includes(k));
    if (Object.keys(ps).length > 0 && length > 0) {
      r.push({ updateParagraphStyle: { objectId: box.objectId, textRange: { type: 'FIXED_RANGE', startIndex: index, endIndex: index + length }, style: ps, fields: Object.keys(ps).sort().join(',') } });
    }
    for (const [start, len, style] of p.parts) {
      const st = pick(style, (k) => k !== 'link');
      if (len <= 0 || Object.keys(st).length === 0) continue;
      r.push({ updateTextStyle: { objectId: box.objectId, textRange: { type: 'FIXED_RANGE', startIndex: index + start, endIndex: index + start + len }, style: st, fields: Object.keys(st).sort().join(',') } });
    }
    index += length + 1;
  }
  return r;
}

/** Object id of the entry slide: the first slide whose text contains `{{title}}`. */
export function entrySlideIdIn(presentation: Json): string | null {
  for (const slide of (presentation.slides as Json[] | undefined) ?? []) {
    if (JSON.stringify(slide).includes(ENTRY_MARKER)) return slide.objectId as string;
  }
  return null;
}

const replaceAll = (key: string, value: string, pages?: string[]): Json => ({
  replaceAllText: { containsText: { text: key, matchCase: true }, replaceText: value, ...(pages ? { pageObjectIds: pages } : {}) },
});

/** One batchUpdate: duplicate the entry slide per entry (in reverse, so they end up in date order right after it),
 * fill each copy, delete the original entry slide, then replace the tour-wide placeholders everywhere. */
export function entrySlideRequests(templateSlideId: string, entries: SlideEntry[], globals: Record<string, string>): Json[] {
  const r: Json[] = [];
  const ids = entries.map((_, i) => `agenda_entry_${i}`);
  for (let n = entries.length - 1; n >= 0; n--) r.push({ duplicateObject: { objectId: templateSlideId, objectIds: { [templateSlideId]: ids[n] } } });
  entries.forEach((e, n) => {
    for (const [k, v] of [['{{title}}', e.title], ['{{date}}', e.date], ['{{time}}', e.time], ['{{address}}', e.address], ['{{speakers}}', e.speakers], ['{{details}}', e.details]]) {
      r.push(replaceAll(k, v, [ids[n]]));
    }
  });
  r.push({ deleteObject: { objectId: templateSlideId } });
  for (const k of Object.keys(globals).sort()) r.push(replaceAll(k, globals[k]));
  return r;
}

/** All requests for a copied agenda template: the entry-slide layout or the day boxes, then the tour-wide placeholders.
 * `layout` is "" if the template has neither (then only the tour-wide placeholders apply). */
export function fillSlideRequests(presentation: Json, tour: SlideTour, tz: string = DEFAULT_TIME_ZONE): { requests: Json[]; layout: '' | 'entry slide' | 'agenda box' } {
  const g = slideGlobals(tour);
  const globalsOnly = () => Object.keys(g).sort().map((k) => replaceAll(k, g[k]));
  const slide = entrySlideIdIn(presentation);
  if (slide) return { requests: entrySlideRequests(slide, slideEntries(tour.agenda, tz), g), layout: 'entry slide' };
  const box = agendaBoxIn(presentation);
  if (box) return { requests: [...agendaRequests(box, slideDays(tour, tz)), ...globalsOnly()], layout: 'agenda box' };
  return { requests: globalsOnly(), layout: '' };
}
