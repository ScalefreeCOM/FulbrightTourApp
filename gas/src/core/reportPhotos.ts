import { extractJson } from '../services/ai';
import type { Facts } from './feedback';
import { endIndexOf, textRuns } from './reportDocument';
import { addDays, formatIso, formatWall } from './agendaFromVisits';
import type { Wall } from './agendaFromVisits';

/**
 * Photos for the reports. The Mac app keeps the WhatsApp group's photos in the Drive folder "<program> – WhatsApp
 * photos" and prepares a reduced preview (JPEG, longest side 768 px) of every one of them in the sub-folder
 * "previews", with the same file name as the original. The web app reads only that: the AI looks at the previews and
 * picks 3 to 5; the originals (found by the same name in the parent folder) are inserted into the report.
 * Port of Logic/ReportPhotos.swift without the LinkedIn parts and without image resizing.
 *
 * Shared contract with the Mac app (do not change one side alone): the folder name (`whatsappPhotosFolderName` in
 * driveStructure.ts), the sub-folder name `PREVIEWS_FOLDER`, the same-name rule and the file-name timestamp
 * "yyyy-MM-dd HH.mm.ss" (wall-clock time, as the Mac app wrote it).
 */

export const PHOTOS_HEADING = 'Impressions from the tour';
export const PHOTOS_MARKER = '{{photos}}';
export const PREVIEWS_FOLDER = 'previews';
export const MAX_CANDIDATES = 24;
/** Placeholder paragraph for one photo; the Docs service replaces it with the image (see gasFacades.ts). */
export const photoToken = (index: number): string => `{{photo:${index + 1}}}`;

export interface Candidate {
  fileId: string;
  name: string;
  /** Wall-clock time from the file name, "YYYY-MM-DDTHH:mm:ss" (no zone). */
  date?: string;
}

export interface Choice { photo: Candidate; caption: string }

export interface DriveImage { id: string; name: string; mimeType?: string }

/** Wall-clock time from a synced photo's file name ("2026-09-30 10.15.03 Jane Doe [ABC].jpg"). */
export function dateFromName(name: string): string | undefined {
  const m = name.match(/^(\d{4})-(\d{2})-(\d{2}) (\d{2})\.(\d{2})\.(\d{2})/);
  if (!m) return undefined;
  const [, y, mo, d, h, mi, s] = m;
  if (Number(mo) < 1 || Number(mo) > 12 || Number(d) < 1 || Number(d) > 31 || Number(h) > 23 || Number(mi) > 59 || Number(s) > 59) return undefined;
  return `${y}-${mo}-${d}T${h}:${mi}:${s}`;
}

const wallFromNameDate = (s: string): Wall => {
  const [day, time] = s.split('T');
  const [y, mo, d] = day.split('-').map(Number);
  const [h, mi, sec] = time.split(':').map(Number);
  return { year: y, month: mo, day: d, hour: h, minute: mi, second: sec, weekday: new Date(Date.UTC(y, mo - 1, d)).getUTCDay() };
};

export function images(files: DriveImage[]): Candidate[] {
  return files
    .filter((f) => typeof f.id === 'string' && typeof f.name === 'string' && (f.mimeType ?? '').startsWith('image/'))
    .map((f) => ({ fileId: f.id, name: f.name, date: dateFromName(f.name) }))
    .sort((a, b) => ((a.date ?? '') < (b.date ?? '') ? -1 : (a.date ?? '') > (b.date ?? '') ? 1 : a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
}

/** Photos taken from the day before the tour to two days after it (all, if none), spread evenly over time, at most `max`. */
export function spread(files: DriveImage[], start: string, end: string, max: number): Candidate[] {
  const all = images(files);
  const from = `${addDays(start, -1)}T00:00:00`;
  const to = `${addDays(end, 3)}T00:00:00`;
  const during = all.filter((c) => c.date !== undefined && c.date >= from && c.date < to);
  const pool = during.length === 0 ? all : during;
  if (max <= 0) return [];
  if (pool.length <= max) return pool;
  return Array.from({ length: max }, (_, i) => pool[Math.floor((i * pool.length) / max)]);
}

/** The images to show the AI: at most `max` (default `MAX_CANDIDATES`, configurable), in time order. */
export function candidates(files: DriveImage[], start: string, end: string, max: number = MAX_CANDIDATES): Candidate[] {
  return spread(files, start, end, max);
}

const photoTime = (c: Candidate): string => (c.date ? formatWall(wallFromNameDate(c.date), 'EEE d MMM yyyy, HH:mm') : '');

/** Prompt for choosing; the images are sent as P1, P2 … with their date and time only (no sender names). */
export function photoPrompt(cands: Candidate[], facts: Facts, publication: boolean): { system: string; prompt: string; labels: string[] } {
  const labels = cands.map((c, i) => `P${i + 1}` + (c.date ? ` — taken ${photoTime(c)}` : ''));
  const agenda = facts.agenda.map((a) => `- ${formatIso(a.date, facts.timeZone, 'EEE d MMM yyyy, HH:mm')}: ${a.title}` + (a.location === '' ? '' : `, ${a.location}`));
  const system = `You choose photos for the report of a Fulbright study tour to ${facts.city}. Pick 3 to 5 photos (all of them ` +
    'if there are fewer than 3) that together show the tour best: the visits and venues, the group at work, the city.\n' +
    'Prefer sharp, well-lit, varied photos from different days. Never pick screenshots, photos of documents or ' +
    'screens, blurry or dark photos, near-duplicates, or private or embarrassing moments.' +
    (publication ? ' This report will be published: prefer group and venue photos over close-ups of a single identifiable person.' : '') + '\n' +
    'For each photo write a short caption (max. 20 words) in English. Say only what the photo shows; you may name the visit ' +
    "or place when the photo's time matches an agenda entry or visit below. Name the speakers or panelists shown, with " +
    'their role, when the photo\'s time matches a visit whose speakers are listed below and the photo clearly shows that ' +
    'session (e.g. "Panel with Jane Doe, MEP (Renew), and John Doe, Example University"); never write "a speaker" or ' +
    '"four panelists" when the names are known. Without names, describe the session (e.g. "Panel on AI governance at ' +
    'the Example Representation"). Plain and factual: no filler such as "poses for a photo" or "participates in a ' +
    'discussion" — a group photo is simply "The group outside the European Commission". Never name participants and ' +
    'never invent details.\n' +
    'Answer as JSON: {"photos": [{"id": "P3", "caption": "…"}]} in the order they should appear.';
  const visits = facts.visits.map((v) => '- ' + (v.date ? formatIso(v.date, facts.timeZone, 'EEE d MMM yyyy, HH:mm') + ': ' : '') + v.organization
    + (v.speakers.length === 0 ? '' : ' — speakers: ' + v.speakers.join('; ')));
  const prompt = `Tour agenda (confirmed entries):\n${agenda.length === 0 ? '(none)' : agenda.join('\n')}\n\n` +
    `Confirmed visits and their speakers ("Name, Title"):\n${visits.length === 0 ? '(none)' : visits.join('\n')}\n\n` +
    `The photos are attached in this order, each with its id and the time it was taken:\n${labels.join('\n')}`;
  return { system, prompt, labels };
}

/** The AI's choice: known ids, no duplicates, at most 5. */
export function choices(text: string, cands: Candidate[]): Choice[] {
  const a = extractJson<{ photos?: { id?: unknown; caption?: unknown }[] }>(text);
  if (!a || !Array.isArray(a.photos)) return [];
  const seen = new Set<number>(), out: Choice[] = [];
  for (const p of a.photos) {
    if (typeof p?.id !== 'string') continue;
    const n = Number(p.id.toUpperCase().replace(/P/g, '').trim());
    if (!Number.isInteger(n) || n < 1 || n > cands.length || seen.has(n)) continue;
    seen.add(n);
    const caption = (typeof p.caption === 'string' ? p.caption : '').trim().replace(/\n/g, ' ');
    out.push({ photo: cands[n - 1], caption: caption.slice(0, 200) });
    if (out.length === 5) break;
  }
  return out;
}

// MARK: Google Docs

type Json = Record<string, any>;

/** Removes the `{{photos}}` paragraph (no photos to add). */
export function removeMarkerRequests(document: Json): Json[] {
  const m = textRuns(document).find((r) => r.text.includes(PHOTOS_MARKER));
  if (!m) return [];
  const at = m.start + m.text.indexOf(PHOTOS_MARKER);
  // the marker paragraph with its line break (it is never the document's last paragraph: endnotes or the template's
  // own text follow; if it is, only the text goes)
  const withBreak = m.text === PHOTOS_MARKER + '\n' && at + PHOTOS_MARKER.length + 1 < endIndexOf(document) + 1;
  return [{ deleteContentRange: { range: { startIndex: at, endIndex: at + PHOTOS_MARKER.length + (withBreak ? 1 : 0) } } }];
}

/** Requests that put the section with the photos (centered, with italic captions) where the `{{photos}}` marker is, else
 * before the "Sources" heading, else at the end of the document. Per photo one paragraph holds `photoToken(i)`, which
 * the Docs image service replaces with the image, and the caption follows below it. */
export function insertRequests(document: Json, captions: string[], heading: string = PHOTOS_HEADING): Json[] {
  if (captions.length === 0) return [];
  const r: Json[] = [];
  const runs = textRuns(document);
  let at: number, lead = '', trail = '';
  const m = runs.find((x) => x.text.includes(PHOTOS_MARKER));
  if (m) {
    at = m.start + m.text.indexOf(PHOTOS_MARKER);
    r.push({ deleteContentRange: { range: { startIndex: at, endIndex: at + PHOTOS_MARKER.length } } });
  } else {
    const s = runs.find((x) => x.text === 'Sources\n');
    if (s) { at = s.start; trail = '\n'; } else { at = endIndexOf(document); lead = '\n'; }
  }
  // paragraphs: heading, then per photo the image paragraph (token) and the caption
  const lines = [heading];
  captions.forEach((c, i) => { lines.push(photoToken(i)); lines.push(c); });
  const text = lead + lines.join('\n') + trail;
  r.push({ insertText: { location: { index: at }, text } });
  const starts: number[] = [];
  let pos = at + lead.length;
  for (const l of lines) { starts.push(pos); pos += l.length + 1; }
  const end = at + text.length;
  r.push({ updateParagraphStyle: { range: { startIndex: at, endIndex: end }, paragraphStyle: { namedStyleType: 'NORMAL_TEXT', alignment: 'CENTER' }, fields: 'namedStyleType,alignment' } });
  r.push({ updateTextStyle: { range: { startIndex: at, endIndex: end }, textStyle: { bold: false, italic: false }, fields: 'bold,italic' } });
  r.push({ updateParagraphStyle: { range: { startIndex: starts[0], endIndex: starts[0] + heading.length + 1 }, paragraphStyle: { namedStyleType: 'HEADING_2', alignment: 'START' }, fields: 'namedStyleType,alignment' } });
  captions.forEach((c, k) => {
    if (c === '') return;
    const s = starts[2 + 2 * k];
    r.push({ updateTextStyle: { range: { startIndex: s, endIndex: s + c.length }, textStyle: { italic: true, fontSize: { magnitude: 9, unit: 'PT' } }, fields: 'italic,fontSize' } });
  });
  return r;
}
