import { INTERNAL_BANNER, QUOTE_RE_SOURCE, highlights, ordinalDate, sources as buildSources } from './feedback';
import type { Draft, Facts, Quote, Source, Summary } from './feedback';
import { wallOf, wallOfDay } from './agendaFromVisits';

/**
 * Fills the report template (a Google Doc copied into the tour folder) with a report draft. Port of
 * Logic/ReportDocument.swift; the requests are Docs API `batchUpdate` requests.
 *
 * Placeholders in the template:
 * - `{{body}}`: the article, inserted with real Docs styles (Heading 2, normal text, italic quotes). Without it the
 *   article is appended at the end.
 * - `{{title}}`, `{{lead}}`, `{{classification}}`: the report's title, lead paragraph and its marking. Any of them
 *   missing: it is put at the top of the article instead.
 * - `{{city}}`, `{{dates}}`, `{{year}}`, `{{date}}` (today): tour facts. The program's database name is never used.
 * - `{{photos}}`: where the report photos go (see reportPhotos.ts).
 */

export const APP_FOOTER = 'Drafted via the Fulbright Study Tours app.';
export const PLACEHOLDERS = ['body', 'title', 'lead', 'classification', 'city', 'dates', 'year', 'date'];
export const EXECUTIVE_SUMMARY_HEADING = 'Executive summary';
export const PHOTOS_MARKER = '{{photos}}';

export type BlockStyle = 'classification' | 'title' | 'lead' | 'heading' | 'paragraph' | 'bullet' | 'quote' | 'endnote';

/** A source reference at a UTF-16 offset within a block's text (becomes an endnote number). */
export interface Footnote { offset: number; text: string }

export interface Block {
  style: BlockStyle;
  text: string;
  /** UTF-16 ranges within `text` to set in italics (inline quotes): [from, to). */
  italic: [number, number][];
  footnotes: Footnote[];
  /** UTF-16 ranges set in superscript (the endnote numbers). */
  superscript: [number, number][];
}

type Json = Record<string, any>;

const block = (style: BlockStyle, text: string, extra: Partial<Block> = {}): Block => ({ style, text, italic: [], footnotes: [], superscript: [], ...extra });

const CITATION_RE_SOURCE = String.raw`\s*\[\[\s*([A-Za-z]+\d*(?:\s*[,;]\s*[A-Za-z]+\d*)*)\s*\]\]`;

/** The footnote text for a citation's ids ("V2, G1"), or undefined if none of them is a known source. */
export function citationText(ids: string, sources: Record<string, string>): string | undefined {
  const seen = new Set<string>();
  const texts = ids.split(/[,;]/).map((s) => s.trim().toUpperCase()).filter((id) => !seen.has(id) && !!seen.add(id)).map((id) => sources[id]).filter((t): t is string => t !== undefined);
  return texts.length === 0 ? undefined : texts.join('; ');
}

/** Resolves {{Qn}} / {{An}} markers into “quote” — attribution and [[id]] citations into footnotes; unknown markers and
 * ids are dropped first, so the italic ranges and footnote offsets (UTF-16) stay exact. */
export function resolve(text: string, quotes: Quote[], sources: Record<string, string> = {}): { text: string; italic: [number, number][]; footnotes: Footnote[] } {
  const byId = new Map(quotes.map((q) => [q.id, q] as const));
  // 1. drop unknown quote markers and tidy the gaps
  let clean = text.replace(new RegExp(QUOTE_RE_SOURCE, 'g'), (m, id: string) => (byId.has(id) ? m : ''));
  while (clean.includes('  ')) clean = clean.split('  ').join(' ');
  clean = clean.replace(/^[ \t]+|[ \t]+$/g, '');
  // 2. resolve quotes and citations in text order
  const found: { index: number; length: number; id: string; quote: boolean }[] = [];
  for (const m of clean.matchAll(new RegExp(QUOTE_RE_SOURCE, 'g'))) found.push({ index: m.index!, length: m[0].length, id: m[1], quote: true });
  for (const m of clean.matchAll(new RegExp(CITATION_RE_SOURCE, 'g'))) found.push({ index: m.index!, length: m[0].length, id: m[1], quote: false });
  found.sort((a, b) => a.index - b.index);
  let out = '', last = 0;
  const italic: [number, number][] = [], notes: Footnote[] = [];
  for (const m of found) {
    if (m.index < last) continue;
    out += clean.slice(last, m.index);
    const q = m.quote ? byId.get(m.id) : undefined;
    if (q) {
      const start = out.length;
      out += `“${q.text}”`;
      italic.push([start, out.length]);
      out += ` — ${q.attribution ?? 'a participant'}`;
      const t = sources[q.id];
      if (t !== undefined) notes.push({ offset: out.length, text: t });
    } else if (!m.quote) {
      const t = citationText(m.id, sources);
      if (t !== undefined) notes.push({ offset: out.length, text: t });
    }
    last = m.index + m.length;
  }
  out += clean.slice(last);
  // a citation that ended the text leaves nothing behind; keep offsets inside the text
  const trimmed = out.replace(/\s+$/, '');
  return { text: trimmed, italic, footnotes: notes.map((n) => ({ offset: Math.min(n.offset, trimmed.length), text: n.text })) };
}

/** The number of an endnote: a source cited again keeps its number. */
export function endnote(text: string, notes: string[]): number {
  const i = notes.indexOf(text);
  if (i >= 0) return i + 1;
  notes.push(text);
  return notes.length;
}

/** The article as blocks. Title, lead and classification are included only when the template has no placeholder for them. */
export function blocks(d: Draft, quotes: Quote[], highlightsHeading: string, classification: string, templateText: string,
  sourceList: Source[] = [], photosMarker = false): Block[] {
  const src: Record<string, string> = {};
  for (const s of sourceList) if (!(s.id in src)) src[s.id] = s.text;
  const b: Block[] = [];
  if (!templateText.includes('{{classification}}') && classification !== '') b.push(block('classification', classification));
  if (!templateText.includes('{{title}}')) b.push(block('title', d.title));
  if (!templateText.includes('{{lead}}')) {
    const r = resolve(d.lead, quotes, src);
    b.push(block('lead', r.text, { italic: r.italic, footnotes: r.footnotes }));
  }
  // executive summary (internal report): key points as a bulleted list right after the lead
  const points = (d.executiveSummary ?? []).map((p) => resolve(p, quotes, src)).filter((r) => r.text !== '');
  if (points.length > 0) {
    b.push(block('heading', EXECUTIVE_SUMMARY_HEADING));
    for (const r of points) b.push(block('bullet', r.text, { italic: r.italic, footnotes: r.footnotes }));
  }
  for (const s of d.sections) {
    b.push(block('heading', s.heading));
    for (const p of s.paragraphs) {
      const r = resolve(p, quotes, src);
      if (r.text !== '') b.push(block('paragraph', r.text, { italic: r.italic, footnotes: r.footnotes }));
    }
  }
  const hl = highlights(d, quotes);   // never one already quoted in the text
  if (hl.length > 0) {
    b.push(block('heading', highlightsHeading));
    for (const q of hl) {
      const quoted = `“${q.text}”`;
      const text = `${quoted} — ${q.attribution ?? 'a participant'}`;
      b.push(block('quote', text, { italic: [[0, quoted.length]], footnotes: src[q.id] !== undefined ? [{ offset: text.length, text: src[q.id] }] : [] }));
    }
  }
  // where the report photos go (replaced by them afterwards, see reportPhotos.ts)
  if (photosMarker) b.push(block('paragraph', PHOTOS_MARKER));
  return endnotes(b);
}

/** Turns the references into endnotes: a superscript number where each source is cited (a source cited again keeps its
 * number) and a "Sources" section with the numbered list at the end. Without references: unchanged. */
export function endnotes(list: Block[], heading = 'Sources'): Block[] {
  const notes: string[] = [];
  const out = list.map((b0) => {
    if (b0.footnotes.length === 0) return b0;
    const b: Block = { ...b0, italic: [...b0.italic], superscript: [...b0.superscript], footnotes: [] };
    let shift = 0, last = 0, text = '';
    for (const f of [...b0.footnotes].sort((x, y) => x.offset - y.offset)) {
      text += b0.text.slice(last, f.offset);
      const n = endnote(f.text, notes);
      const mark = String(n);
      const at = f.offset + shift;
      b.italic = b.italic.map(([lo, hi]) => (lo >= at ? [lo + mark.length, hi + mark.length] as [number, number] : [lo, hi] as [number, number]));
      b.superscript.push([at, at + mark.length]);
      text += mark; shift += mark.length; last = f.offset;
    }
    b.text = text + b0.text.slice(last);
    return b;
  });
  if (notes.length === 0) return out;
  out.push(block('heading', heading));
  notes.forEach((n, i) => out.push(block('endnote', `${i + 1}. ${n}`)));
  return out;
}

// MARK: Docs structure

export interface TextRun { start: number; text: string }

/** Every text run of a Docs API document with its start index (body, including table cells). */
export function textRuns(document: Json): TextRun[] {
  const out: TextRun[] = [];
  const walk = (content: Json[] | undefined) => {
    for (const el of content ?? []) {
      for (const e of (el.paragraph?.elements as Json[] | undefined) ?? []) {
        if (typeof e.textRun?.content === 'string') out.push({ start: e.startIndex ?? el.startIndex ?? 0, text: e.textRun.content });
      }
      for (const row of (el.table?.tableRows as Json[] | undefined) ?? []) for (const cell of (row.tableCells as Json[] | undefined) ?? []) walk(cell.content);
    }
  };
  walk(bodyContent(document));
  return out;
}

function bodyContent(document: Json): Json[] | undefined {
  return (document.body?.content ?? document.tabs?.[0]?.documentTab?.body?.content) as Json[] | undefined;
}

/** The document's plain text. */
export const plainText = (document: Json): string => textRuns(document).map((r) => r.text).join('');

/** Where the first occurrence of `marker` is (Docs index), or undefined. */
export function markerIndex(document: Json, marker: string): number | undefined {
  for (const run of textRuns(document)) {
    const i = run.text.indexOf(marker);
    if (i >= 0) return run.start + i;
  }
  return undefined;
}

/** Index just before the document body's final newline (to append at the end). */
export function endIndexOf(document: Json): number {
  const content = bodyContent(document);
  const last = content?.[content.length - 1]?.endIndex ?? 2;
  return Math.max(1, last - 1);
}

const namedStyle = (s: BlockStyle): string => (s === 'title' ? 'TITLE' : s === 'heading' ? 'HEADING_2' : 'NORMAL_TEXT');

export interface RGB { red: number; green: number; blue: number }

/** One Docs batchUpdate: put the article where `{{body}}` is (or at the end), style it, then replace the simple
 * placeholders. Index-based requests come first, before any text replacement shifts the indexes. `footer`: a small
 * last paragraph at the very end (after anything the template has below `{{body}}`). */
export function fillRequests(document: Json, list: Block[], values: Record<string, string>, classificationColor: RGB, footer?: string): Json[] {
  const r: Json[] = [];
  // the footer first: it goes to the end, so the later (lower) indexes are not shifted by it
  if (footer) {
    const end = endIndexOf(document), start = end + 1, len = footer.length;
    const range = { startIndex: start, endIndex: start + len };
    r.push({ insertText: { location: { index: end }, text: '\n' + footer } });
    r.push({ updateParagraphStyle: { range, paragraphStyle: { namedStyleType: 'NORMAL_TEXT', alignment: 'START' }, fields: 'namedStyleType,alignment' } });
    r.push({ updateTextStyle: { range, textStyle: { bold: false, italic: false, fontSize: { magnitude: 9, unit: 'PT' } }, fields: 'bold,italic,fontSize' } });
    const m = footer.match(/https?:\/\/\S+/);
    if (m && m.index !== undefined) {
      r.push({ updateTextStyle: { range: { startIndex: start + m.index, endIndex: start + m.index + m[0].length }, textStyle: { link: { url: m[0] } }, fields: 'link' } });
    }
  }
  let at: number, prefix = '';
  const bodyAt = markerIndex(document, '{{body}}');
  if (bodyAt !== undefined) {
    at = bodyAt;
    r.push({ deleteContentRange: { range: { startIndex: bodyAt, endIndex: bodyAt + '{{body}}'.length } } });
  } else {
    at = endIndexOf(document); prefix = '\n';
  }
  const text = prefix + list.map((b) => b.text).join('\n');
  if (list.length > 0) {
    r.push({ insertText: { location: { index: at }, text } });
    r.push({ updateTextStyle: { range: { startIndex: at, endIndex: at + text.length }, textStyle: { bold: false, italic: false }, fields: 'bold,italic' } });
    let pos = at + prefix.length;
    for (const b of list) {
      const len = b.text.length;
      const range = { startIndex: pos, endIndex: pos + Math.max(len, 1) };
      const para: Json = { namedStyleType: namedStyle(b.style) };
      let fields = 'namedStyleType';
      if (b.style === 'quote') {
        para.indentStart = { magnitude: 36, unit: 'PT' }; para.indentFirstLine = { magnitude: 36, unit: 'PT' };
        fields += ',indentStart,indentFirstLine';
      }
      if (b.style === 'endnote') { para.alignment = 'START'; fields += ',alignment'; }   // long links break badly in justified text
      r.push({ updateParagraphStyle: { range, paragraphStyle: para, fields } });
      if (b.style === 'bullet') r.push({ createParagraphBullets: { range, bulletPreset: 'BULLET_DISC_CIRCLE_SQUARE' } });
      if (b.style === 'classification' && len > 0) {
        r.push({ updateTextStyle: { range: { startIndex: pos, endIndex: pos + len }, textStyle: { bold: true, foregroundColor: { color: { rgbColor: classificationColor } } }, fields: 'bold,foregroundColor' } });
      }
      if (b.style === 'lead' && len > 0) {
        r.push({ updateTextStyle: { range: { startIndex: pos, endIndex: pos + len }, textStyle: { italic: true }, fields: 'italic' } });
      }
      for (const [lo, hi] of b.italic) {
        if (hi <= len) r.push({ updateTextStyle: { range: { startIndex: pos + lo, endIndex: pos + hi }, textStyle: { italic: true }, fields: 'italic' } });
      }
      pos += len + 1;
    }
    // endnote numbers in superscript, endnotes themselves smaller
    pos = at + prefix.length;
    for (const b of list) {
      for (const [lo, hi] of b.superscript) {
        r.push({ updateTextStyle: { range: { startIndex: pos + lo, endIndex: pos + hi }, textStyle: { baselineOffset: 'SUPERSCRIPT' }, fields: 'baselineOffset' } });
      }
      if (b.style === 'endnote' && b.text !== '') {
        r.push({ updateTextStyle: { range: { startIndex: pos, endIndex: pos + b.text.length }, textStyle: { fontSize: { magnitude: 9, unit: 'PT' } }, fields: 'fontSize' } });
      }
      pos += b.text.length + 1;
    }
  }
  for (const k of Object.keys(values).sort()) {
    r.push({ replaceAllText: { containsText: { text: `{{${k}}}`, matchCase: true }, replaceText: values[k] } });
  }
  return r;
}

/** Values for the simple placeholders. `nowIso`/`tz`: for `{{date}}` (today). */
export function placeholderValues(d: Draft, quotes: Quote[], classification: string, facts: Facts, nowIso: string): Record<string, string> {
  const s = wallOfDay(facts.start), e = wallOfDay(facts.end);
  const end = ordinalDate(e);
  const sameMonth = s.year === e.year && s.month === e.month;
  const dates = facts.start === facts.end ? end : `${ordinalDate(s, !sameMonth, false)} – ${end}`;
  // placeholder text carries no endnotes: citations in the lead are dropped there
  return { title: d.title, lead: resolve(d.lead, quotes).text, classification, city: facts.city, dates, year: String(s.year), date: ordinalDate(wallOf(nowIso, facts.timeZone)) };
}

// MARK: HTML fallback (a plain Google Doc made by uploading HTML)

const esc = (s: string): string => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

/** A paragraph as HTML: quotes inserted, [[…]] citations as numbered endnote references whose texts are collected in `notes`. */
function paragraphHTML(text: string, quotes: Quote[], src: Record<string, string>, notes: string[]): string {
  const r = resolve(text, quotes, src);
  let out = '', last = 0;
  for (const f of r.footnotes) {
    out += esc(r.text.slice(last, f.offset));
    out += `<sup>${endnote(f.text, notes)}</sup>`;
    last = f.offset;
  }
  return out + esc(r.text.slice(last));
}

function documentHTML(d: Draft, banner: string, color: string, quotes: Quote[], sourceList: Source[], highlightsHeading: string): string {
  const src: Record<string, string> = {};
  for (const s of sourceList) if (!(s.id in src)) src[s.id] = s.text;
  const notes: string[] = [];
  let h = '<html><head><meta charset="utf-8"></head><body>';
  if (banner !== '') h += `<p style="color:${color}"><b>${esc(banner)}</b></p>`;
  h += `<h1>${esc(d.title)}</h1>`;
  h += `<p><i>${paragraphHTML(d.lead, quotes, src, notes)}</i></p>`;
  const points = (d.executiveSummary ?? []).filter((p) => p.trim() !== '');
  if (points.length > 0) {
    h += `<h2>${esc(EXECUTIVE_SUMMARY_HEADING)}</h2><ul>`;
    for (const p of points) h += `<li>${paragraphHTML(p, quotes, src, notes)}</li>`;
    h += '</ul>';
  }
  for (const s of d.sections) {
    h += `<h2>${esc(s.heading)}</h2>`;
    for (const p of s.paragraphs) h += `<p>${paragraphHTML(p, quotes, src, notes)}</p>`;
  }
  const hl = highlights(d, quotes);
  if (hl.length > 0) {
    h += `<h2>${esc(highlightsHeading)}</h2>`;
    for (const q of hl) {
      h += `<blockquote><p><i>“${esc(q.text)}” — ${esc(q.attribution ?? 'a participant')}</i>`;
      if (src[q.id] !== undefined) h += `<sup>${endnote(src[q.id], notes)}</sup>`;
      h += '</p></blockquote>';
    }
  }
  if (notes.length > 0) h += '<hr><p><b>Sources</b></p><ol>' + notes.map((n) => `<li>${esc(n)}</li>`).join('') + '</ol>';
  h += `<p style="font-size:9pt">${esc(APP_FOOTER)}</p>`;
  return h + '</body></html>';
}

/** The external report as HTML, marked as fit for publication. It only ever contains the publishable quotes. */
export function reportHTML(d: Draft, summary: Summary | undefined): string {
  return documentHTML(d, '', '#1b5e20', summary?.quotes ?? [], [], 'Voices from the participants');
}

/** The internal report as HTML, marked as internal. Answers are quoted anonymously; only publishable quotes are named.
 * `withSources`: the sources as endnotes (the copy for checking). */
export function internalReportHTML(d: Draft, summary: Summary, facts: Facts, withSources = false): string {
  return documentHTML(d, INTERNAL_BANNER, '#b71c1c', [...summary.quotes, ...summary.answers], withSources ? buildSources(facts, summary, true) : [], 'Selected voices');
}

/** Replaces {{Qn}} / {{An}} markers with the exact quote and its attribution; markers not in `quotes` are removed (so an
 * anonymous answer can never reach the external report). [[…]] citations are dropped. */
export function insertQuotes(text: string, quotes: Quote[]): string {
  return resolve(text, quotes).text;
}
