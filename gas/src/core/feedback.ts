import type { AgendaItem, HostVisit } from './types';
import { extractJson } from '../services/ai';
import { DEFAULT_TIME_ZONE, formatIso, isConfirmed, wallOf, wallOfDay, formatWall } from './agendaFromVisits';
import type { VisitStages, Wall } from './agendaFromVisits';

/**
 * The attendees' feedback form (a Google Form copied from the template) and the report built from its responses.
 * Port of Logic/Feedback.swift.
 *
 * Data protection: quotes are only taken from respondents who agreed in the form's consent question; a name is only
 * shown when the consent answer says so. The AI drafting the report sees the quote texts (no names), overall ratings
 * and public tour facts; the app inserts the quotes and their attribution itself. (No LinkedIn posts in the web app.)
 */

// MARK: Form structure

export type QuestionKind =
  | { type: 'scale'; low: number; high: number }
  | { type: 'choice'; options: string[] }
  | { type: 'text' }
  | { type: 'paragraph' }
  | { type: 'other' };

export interface Question { id: string; title: string; kind: QuestionKind }
export interface FeedbackForm { title: string; responderURL: string; questions: Question[] }

type Json = Record<string, any>;

const clean = (s: string): string => s.replace(/\n/g, ' ').trim();

function kindOf(q: Json): QuestionKind {
  if (q.scaleQuestion) return { type: 'scale', low: q.scaleQuestion.low ?? 1, high: q.scaleQuestion.high ?? 5 };
  if (q.ratingQuestion) return { type: 'scale', low: 1, high: q.ratingQuestion.ratingScaleLevel ?? 5 };
  if (q.choiceQuestion) return { type: 'choice', options: ((q.choiceQuestion.options as Json[] | undefined) ?? []).map((o) => o.value).filter((v) => typeof v === 'string') };
  if (q.textQuestion) return { type: q.textQuestion.paragraph === true ? 'paragraph' : 'text' };
  return { type: 'other' };
}

/** Parses a Forms API `forms.get` result. */
export function parseForm(json: Json): FeedbackForm {
  const questions: Question[] = [];
  for (const item of (json.items as Json[] | undefined) ?? []) {
    const itemTitle = clean(typeof item.title === 'string' ? item.title : '');
    const q = item.questionItem?.question as Json | undefined;
    if (q && typeof q.questionId === 'string') {
      questions.push({ id: q.questionId, title: itemTitle, kind: kindOf(q) });
    } else if (item.questionGroupItem) {
      // grid: one question per row; numeric columns (1…5) count as a scale
      const group = item.questionGroupItem as Json;
      const values = ((group.grid?.columns?.options as Json[] | undefined) ?? []).map((o) => o.value).filter((v) => typeof v === 'string') as string[];
      const numbers = values.filter(isInt).map((v) => Number(v.trim()));
      const kind: QuestionKind = numbers.length > 0 && numbers.length === values.length
        ? { type: 'scale', low: Math.min(...numbers), high: Math.max(...numbers) } : { type: 'choice', options: values };
      for (const row of (group.questions as Json[] | undefined) ?? []) {
        if (typeof row.questionId !== 'string') continue;
        const rowTitle = clean(typeof row.rowQuestion?.title === 'string' ? row.rowQuestion.title : '');
        questions.push({ id: row.questionId, title: rowTitle === '' ? itemTitle : `${itemTitle} – ${rowTitle}`, kind });
      }
    }
  }
  return { title: json.info?.title ?? '', responderURL: json.responderUri ?? '', questions };
}

const isInt = (s: string): boolean => /^\s*-?\d+\s*$/.test(s);

/** Key of the respondent's collected email in a parsed response. */
export const RESPONDENT_EMAIL_KEY = '_respondentEmail';

export type ParsedResponse = Record<string, string[]>;

/** Parses `forms.responses.list` results: one object per response, question id → answer values. */
export function parseResponses(responses: Json[]): ParsedResponse[] {
  return responses.map((r) => {
    const out: ParsedResponse = {};
    for (const [qid, a] of Object.entries((r.answers as Json | undefined) ?? {})) {
      const values = (((a as Json)?.textAnswers?.answers as Json[] | undefined) ?? []).map((x) => x.value).filter((v) => typeof v === 'string') as string[];
      if (values.length > 0) out[qid] = values;
    }
    if (typeof r.respondentEmail === 'string' && r.respondentEmail !== '') out[RESPONDENT_EMAIL_KEY] = [r.respondentEmail];
    return out;
  });
}

// MARK: Question roles

export const DEFAULT_CONSENT_KEYWORDS = ['quote', 'quoted', 'quoting', 'publish', 'publication', 'consent', 'permission',
  'zitier', 'veröffentlich', 'einverstanden', 'einwilligung'];

export interface Roles {
  consent?: Question;
  name?: Question;
  quoteSources: Question[];
  /** A free-text question asking for a quote to publish: answering it is the consent, and only its answers are
   * quoted, with the respondent's name. */
  publishQuote?: Question;
}

const PERSONAL = ['mail', 'phone', 'telefon', 'organi', 'company', 'institution', 'firma', 'position', 'job'];
const NAME_WORD = /\bname\b/;
const isText = (q: Question): boolean => q.kind.type === 'text' || q.kind.type === 'paragraph';

/** Which question asks for consent, which for the name, and which free-text questions may supply quotes. */
export function roles(form: FeedbackForm, consentKeywords: string[] = []): Roles {
  const keywords = (consentKeywords.length === 0 ? DEFAULT_CONSENT_KEYWORDS : consentKeywords).map((k) => k.toLowerCase());
  const matches = (q: Question) => { const t = q.title.toLowerCase(); return keywords.some((k) => t.includes(k)); };
  // prefer a choice question (yes / anonymously / no); otherwise a free-text question asking for a quote to
  // publish is the quote itself; otherwise any matching question
  const choiceConsent = form.questions.find((q) => q.kind.type === 'choice' && matches(q));
  const publishQuote = choiceConsent ? undefined : form.questions.find((q) => isText(q) && matches(q));
  const consent = choiceConsent ?? (publishQuote ? undefined : form.questions.find(matches));
  const name = form.questions.find((q) => {
    // the quote question ("… publish with your name?") mentions a name but is not the name question
    if (q.id === consent?.id || q.id === publishQuote?.id || q.kind.type !== 'text') return false;
    const t = q.title.toLowerCase();
    return NAME_WORD.test(t) && !PERSONAL.some((p) => t.includes(p));
  });
  const quoteSources = form.questions.filter((q) => {
    if (q.id === consent?.id || q.id === name?.id || !isText(q)) return false;
    const t = q.title.toLowerCase();
    return !PERSONAL.some((p) => t.includes(p)) && !NAME_WORD.test(t);
  });
  if (publishQuote) return { consent: undefined, name, quoteSources: [publishQuote], publishQuote };
  return { consent, name, quoteSources };
}

// MARK: Consent

export type Consent = 'named' | 'anonymous' | 'none';

const NEGATIVES = [/^\s*no\b/, /^\s*nein\b/, /\bdo not\b/, /\bdon't\b/, /\bdisagree\b/, /\bnot agree\b/, /\bnot at all\b/,
  /\bnot be quoted\b/, /\bnot to be quoted\b/, /\bkeine\b/, /\bnicht einverstanden\b/, /\bmöchte nicht\b/];

/** Interprets the answer to the consent question. Conservative: unclear answers are "no", and a plain "yes" quotes
 * anonymously: a name is only used when the answer mentions it. */
export function consent(answers: string[]): Consent {
  const a = answers.join(' ').toLowerCase();
  if (a.trim() === '') return 'none';
  const anonymous = ['anonym', 'without my name', 'without name', 'without naming', 'not with my name', 'no name',
    'initials', 'ohne namen', 'ohne meinen namen', 'nicht namentlich', 'nicht mit namen', 'nicht mit meinem namen'];
  if (NEGATIVES.some((re) => re.test(a))) return 'none';
  if (anonymous.some((x) => a.includes(x))) return 'anonymous';
  const words = ['yes', 'ja', 'ok', 'okay', 'sure', 'may'];   // whole words only ("ja" is not "Jahr")
  const stems = ['agree', 'consent', 'einverstanden', 'zustimm', 'gerne', 'happy to'];
  const positive = words.some((w) => new RegExp(`\\b${w}\\b`).test(a)) || stems.some((s) => a.includes(s));
  if (!positive) return 'none';
  const named = ['with my name', 'with name', 'full name', 'by name', 'mit namen', 'mit meinem namen', 'namentlich'];
  return named.some((x) => a.includes(x)) ? 'named' : 'anonymous';
}

// MARK: Summary

export interface Rating { question: string; average: number; low: number; high: number; count: number }
export interface Choice { question: string; counts: { option: string; count: number }[]; total: number }
export interface Quote {
  /** "Q1", "Q2" … (publishable quotes) or "A1" … (anonymous answers): the marker the AI uses. */
  id: string;
  text: string;
  /** The respondent's name, only with consent to be named. */
  attribution?: string;
  question: string;
}

export interface Summary {
  responseCount: number;
  roles: Roles;
  ratings: Rating[];
  choices: Choice[];
  quotes: Quote[];
  /** Respondents who allow quotes (named or anonymous). */
  consented: number;
  named: number;
  /** Every free-text answer of every respondent, without names ("A1", "A2" …), for the internal report only. */
  answers: Quote[];
}

/** Minimum length for an answer to be offered as a quote (short answers like "Berlin" are not quotes). */
export function isQuotable(s: string): boolean {
  const t = s.trim();
  return t.length >= 25 && t.split(/\s+/).filter(Boolean).length >= 5;
}

/** Answers to a publishable-quote question that mean "no quote". */
export function isNoQuote(s: string): boolean {
  const t = s.replace(/^[\s\p{P}]+|[\s\p{P}]+$/gu, '').toLowerCase();
  return t === '' || ['no', 'none', 'nope', 'n/a', 'na', 'nothing', 'no quote', 'nein', 'keine', 'kein', 'nichts', '-'].includes(t);
}

const fold = (s: string): string => Array.from(s.normalize('NFC')).map((c) => c.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase()).join('');

/** The answer without the respondent's own name signed at its end ("… study trip! Jane Doe"), which would otherwise
 * appear twice next to the attribution (or give an anonymous answer away). Full name or first name. */
export function strippingSignature(text: string, name?: string): string {
  let t = text.trim();
  const full = name?.trim();
  if (!full) return t;
  const first = full.split(' ')[0];
  const candidates = [full, ...(first.length >= 3 && first !== full ? [first] : [])];
  for (const n of candidates) {
    const ft = fold(t), fn = fold(n);
    if (ft.length !== t.length || fn.length !== n.length || !ft.endsWith(fn)) continue;
    const before = t.slice(0, t.length - n.length);
    // only a signature: after the end of a sentence, a line break or a dash, not the end of a sentence about someone
    const trimmedBefore = before.replace(/[ \t]+$/, '');
    const mark = trimmedBefore.slice(-1);
    if (!(before === '' || trimmedBefore.endsWith('\n') || (mark !== '' && '.!?…)"”-–—,;'.includes(mark)))) continue;
    const rest = before.replace(/^[ \n\t\-–—,;]+|[ \n\t\-–—,;]+$/g, '');
    if (rest === '') return t;
    t = rest;
    break;
  }
  return t;
}

const firstValue = (r: ParsedResponse, id?: string): string | undefined => {
  if (!id) return undefined;
  const v = r[id]?.[0]?.trim();
  return v ? v : undefined;
};

/** `namesByEmail`: attendees' names by lower-cased email, for forms that collect emails instead of asking the name. */
export function summarize(form: FeedbackForm, responses: ParsedResponse[], consentKeywords: string[] = [], namesByEmail: Record<string, string> = {}): Summary {
  const rl = roles(form, consentKeywords);
  const ratings: Rating[] = [], choices: Choice[] = [];
  for (const q of form.questions) {
    if (q.id === rl.consent?.id || q.id === rl.name?.id) continue;
    if (q.kind.type === 'scale') {
      const v = responses.map((r) => r[q.id]?.[0]).filter((x): x is string => x !== undefined).map((x) => Number(x.trim())).filter((n) => Number.isFinite(n));
      if (v.length > 0) ratings.push({ question: q.title, average: v.reduce((a, b) => a + b, 0) / v.length, low: q.kind.low, high: q.kind.high, count: v.length });
    } else if (q.kind.type === 'choice') {
      const c = new Map<string, number>();
      for (const r of responses) for (const v of r[q.id] ?? []) c.set(v, (c.get(v) ?? 0) + 1);
      const total = responses.filter((r) => r[q.id] !== undefined).length;
      if (total === 0) continue;
      const options = q.kind.options;
      const ordered = [...options.filter((o) => c.has(o)), ...[...c.keys()].filter((k) => !options.includes(k)).sort()];
      choices.push({ question: q.title, counts: ordered.map((o) => ({ option: o, count: c.get(o) ?? 0 })), total });
    }
  }
  const quotes: Quote[] = [];
  let consented = 0, named = 0;
  const pq = rl.publishQuote;
  if (pq) {
    for (const r of responses) {
      const texts = (r[pq.id] ?? []).map((t) => t.trim()).filter((t) => !isNoQuote(t));
      if (texts.length === 0) continue;
      consented += 1;
      const typed = firstValue(r, rl.name?.id);
      const email = r[RESPONDENT_EMAIL_KEY]?.[0];
      const byEmail = email ? namesByEmail[email.toLowerCase()] : undefined;
      const attribution = typed ?? byEmail;
      if (attribution !== undefined) named += 1;
      for (const text of texts) quotes.push({ id: `Q${quotes.length + 1}`, text: strippingSignature(text, attribution ?? typed), attribution, question: pq.title });
    }
  } else if (rl.consent) {
    for (const r of responses) {
      const level = consent(r[rl.consent.id] ?? []);
      if (level === 'none') continue;
      consented += 1;
      const nm = firstValue(r, rl.name?.id);
      const attribution = level === 'named' ? nm : undefined;
      if (attribution !== undefined) named += 1;
      for (const q of rl.quoteSources) {
        for (const text of r[q.id] ?? []) {
          if (isQuotable(text)) quotes.push({ id: `Q${quotes.length + 1}`, text: strippingSignature(text, nm), attribution, question: q.title });
        }
      }
    }
  }
  // all free-text answers, anonymous, grouped by question in form order (internal report)
  const answers: Quote[] = [];
  for (const q of form.questions) {
    if (!isText(q) || q.id === rl.consent?.id || q.id === rl.name?.id || q.id === rl.publishQuote?.id) continue;
    const t = q.title.toLowerCase();
    if (PERSONAL.some((p) => t.includes(p)) || NAME_WORD.test(t)) continue;
    for (const r of responses) {
      // a signature under the answer would give the respondent away: removed
      const email = r[RESPONDENT_EMAIL_KEY]?.[0];
      const nm = r[rl.name?.id ?? '']?.[0]?.trim() ?? (email ? namesByEmail[email.toLowerCase()] : undefined);
      for (const v of r[q.id] ?? []) {
        if (!isNoQuote(v)) answers.push({ id: `A${answers.length + 1}`, text: strippingSignature(v, nm), question: q.title });
      }
    }
  }
  return { responseCount: responses.length, roles: rl, ratings, choices, quotes, consented, named, answers };
}

// MARK: Tour facts for the report

/** Public facts about the tour for the report (no attendee data). */
export interface Facts {
  tourName: string;
  city: string;
  /** "YYYY-MM-DD" */
  start: string;
  end: string;
  attendees?: number;
  visits: { organization: string; date?: string; speakers: string[] }[];
  agenda: { title: string; date: string; location: string }[];
  timeZone: string;
}

export interface TourInfo { name: string; city: string; start: string; end: string; agenda: AgendaItem[] }

/** The report's tour facts. Only Closed Won host visits count: the visit list holds just those, and the agenda drops
 * every entry linked to another visit, every tentative entry and visit entries that are not linked to an Opportunity
 * (they cannot be checked). `excluded` names the agenda entries left out. `visits` should be freshly loaded. */
export function reportFacts(tour: TourInfo, visits: HostVisit[], attendees: number | undefined, stages: VisitStages, tz: string = DEFAULT_TIME_ZONE): { facts: Facts; excluded: string[] } {
  const won = visits.filter((v) => isConfirmed(v, stages)).sort((a, b) => (a.visitStart ? Date.parse(a.visitStart) : Infinity) - (b.visitStart ? Date.parse(b.visitStart) : Infinity));
  const wonIds = new Set(won.map((v) => v.id));
  const agenda: AgendaItem[] = [], excluded: string[] = [];
  for (const item of tour.agenda.filter((i) => i.publicItem).sort((a, b) => Date.parse(a.start) - Date.parse(b.start))) {
    if (item.opportunityId) {
      // the visit itself is in the visit list; a non-won one is left out
      if (!wonIds.has(item.opportunityId)) excluded.push(item.title);
    } else if (item.tentative === true || item.kind === 'Host visit') {
      excluded.push(item.title);
    } else {
      agenda.push(item);
    }
  }
  const facts: Facts = {
    tourName: tour.name, city: tour.city, start: tour.start, end: tour.end, attendees, timeZone: tz,
    visits: won.map((v) => ({ organization: v.organization === '' ? v.name : v.organization, date: v.visitStart, speakers: v.speakers })),
    agenda: agenda.map((i) => ({ title: i.title, date: i.start, location: i.location })),
  };
  return { facts, excluded };
}

// MARK: Draft

export interface Draft {
  title: string;
  lead: string;
  sections: { heading: string; paragraphs: string[] }[];
  highlightQuotes?: string[];
  /** Internal report: the key points for readers in a hurry (bullets after the lead). */
  executiveSummary?: string[];
}

export const QUOTE_RE_SOURCE = String.raw`\{\{\s*([QA]\d+)\s*\}\}`;

/** The draft in an AI answer (JSON, possibly in a code fence); null if it is not usable. */
export function parseDraft(text: string): Draft | null {
  const o = extractJson<Json>(text);
  if (!o || typeof o !== 'object' || Array.isArray(o) || typeof o.title !== 'string' || !Array.isArray(o.sections)) return null;
  const strings = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x) => typeof x === 'string') : []);
  return {
    title: o.title, lead: typeof o.lead === 'string' ? o.lead : '',
    sections: (o.sections as Json[]).filter((s) => s && typeof s.heading === 'string').map((s) => ({ heading: s.heading, paragraphs: strings(s.paragraphs) })),
    highlightQuotes: o.highlightQuotes === undefined ? undefined : strings(o.highlightQuotes),
    executiveSummary: o.executiveSummary === undefined ? undefined : strings(o.executiveSummary),
  };
}

const allText = (d: Draft): string[] => [d.title, d.lead, ...(d.executiveSummary ?? []), ...d.sections.flatMap((s) => [s.heading, ...s.paragraphs])];

/** The quote markers ({{Q1}}, {{A3}}) used in the text. */
export function quotedIds(d: Draft): Set<string> {
  const all = [d.lead, ...(d.executiveSummary ?? []), ...d.sections.flatMap((s) => s.paragraphs)].join('\n');
  return new Set([...all.matchAll(new RegExp(QUOTE_RE_SOURCE, 'g'))].map((m) => m[1]));
}

/** The quotes to highlight: known, not already quoted in the text, each once. */
export function highlights(d: Draft, quotes: Quote[]): Quote[] {
  const seen = quotedIds(d);
  const out: Quote[] = [];
  for (const id of d.highlightQuotes ?? []) {
    if (seen.has(id)) continue;
    seen.add(id);
    const q = quotes.find((x) => x.id === id);
    if (q) out.push(q);
  }
  return out;
}

/** The banned phrases found in a draft (case- and diacritic-insensitive), each once, in list order. */
export function styleFindings(d: Draft): string[] {
  const text = fold(allText(d).join('\n'));
  return BANNED_PHRASES.filter((p) => text.includes(fold(p)));
}

// MARK: Dates

/** "1st", "2nd", "3rd", "11th", "22nd" … */
export function ordinal(n: number): string {
  const suffix = n % 100 >= 11 && n % 100 <= 13 ? 'th' : ({ 1: 'st', 2: 'nd', 3: 'rd' } as Record<number, string>)[n % 10] ?? 'th';
  return `${n}${suffix}`;
}

/** A date with the day as an ordinal: "30th September 2026" (`month`/`year` false leave them out). */
export function ordinalDate(w: Wall, month = true, year = true): string {
  let s = ordinal(w.day);
  if (month) s += ' ' + formatWall(w, 'MMMM');
  if (year) s += ' ' + w.year;
  return s;
}

const dayText = (w: Wall): string => `${formatWall(w, 'EEEE')}, ${ordinalDate(w)}`;
const isoDay = (iso: string, tz: string): string => dayText(wallOf(iso, tz));
const calDay = (day: string): string => dayText(wallOfDay(day));
const dateTime = (iso: string, tz: string): string => formatIso(iso, tz, 'EEE d MMM yyyy, HH:mm');
export { dateTime as photoDateTime };

// MARK: Prompts

/** The tour facts block shared by both report prompts. The tour is named by city and dates only, never by the
 * program's database name. */
function factsBlock(f: Facts, ids: boolean): string {
  const tag = (id: string) => (ids ? `[${id}] ` : '- ');
  let p = (ids ? '[T] ' : '') + 'The tour: a European Fulbright Study Tour' + (f.city === '' ? '' : ` to ${f.city}`) + '\n';
  p += (ids ? '[T] ' : '') + `Dates: ${calDay(f.start)} – ${calDay(f.end)}\n`;
  if (f.attendees !== undefined && f.attendees > 0) p += (ids ? '[T] ' : '') + `Number of participants: ${f.attendees}\n`;
  if (f.visits.length > 0) {
    p += '\nConfirmed visits:\n';
    f.visits.forEach((v, i) => {
      p += tag(`V${i + 1}`) + v.organization + (v.date ? ` (${isoDay(v.date, f.timeZone)})` : '');
      p += v.speakers.length === 0 ? '\n' : ` — speakers: ${v.speakers.join('; ')}\n`;
    });
  }
  if (f.agenda.length > 0) {
    p += '\nPublic agenda:\n';
    f.agenda.forEach((a, i) => { p += tag(`G${i + 1}`) + `${isoDay(a.date, f.timeZone)}: ${a.title}` + (a.location === '' ? '' : ` (${a.location})`) + '\n'; });
  }
  return p;
}

const SOURCE_RULE = 'Every detail must come from the material provided: the tour facts and the participants\' feedback. ' +
  'Never invent or embellish names, numbers, quotes, events, places, topics or impressions; if the material does not say it, ' +
  'leave it out rather than filling the gap.';

export const BANNED_PHRASES = [
  'immense', 'unparalleled', 'unprecedented', 'profound', 'demystif', 'deep dive', 'deep-dive', 'fast-paced',
  'unique', 'refreshingly', 'mini-embassy', 'numerous', 'engine room', 'heart of Europe', 'resounding',
  'statecraft', 'EU summits', 'hardwired', 'tapestry', 'delve', 'testament to', 'invaluable', 'game-changer',
  'cutting-edge', 'seamless', 'vibrant', 'showcas', "in today's", 'ever-changing', 'landscape of',
];

/** How the reports should read: sober, concrete, no AI tone. */
export const STYLE_RULE =
  'Write plain, sober, concrete English, as an experienced journalist writes for well-informed alumni. No superlatives, ' +
  'marketing or corporate language, clichés or dramatic metaphors; too much praise makes readers suspicious. Say what ' +
  'happened and what was discussed, with concrete facts instead of adjectives (e.g. "the 27 member states", not "a ' +
  'diverse union"). Avoid filler connectors ("In contrast", "Furthermore", "Moreover", "Adding a fascinating layer") — ' +
  `simply start the next point. Never use these words or phrases: ${BANNED_PHRASES.join(', ')}. Name EU ` +
  'institutions precisely — the European Council (heads of state or government) and the Council of the European Union ' +
  '(ministers) are different bodies; never write "EU summits" — and if the material does not say which body, write only ' +
  'what it says. Introduce abbreviations at first use, e.g. "Members of the European Parliament (MEPs)". No street ' +
  'addresses or landmarks unless they matter to the story. Money paid by participants is "the participation fee", not ' +
  'an "investment". Write dates with ordinal days as in the material, e.g. "Wednesday, 30th September".';

/** Speakers: all of them or none. */
export const SPEAKER_RULE =
  'Name the speakers the material gives — at every visit, not only at some — each with role and affiliation as given, ' +
  'e.g. "Jane Doe, Member of the European Parliament (EPP)" or "John Doe, Adviser in the Directorate-General for Research ' +
  'and Innovation (DG RTD) at the European Commission". Use the party group of MEPs and the Directorate-General of ' +
  'Commission staff when the material gives them. Never invent a name, role or affiliation; for a visit without speakers ' +
  'in the material, name the institution only.';

/** Quotes the reviewers did not want: an answer that is unkind to a speaker or host, or an aside about the respondent. */
export const QUOTE_RULE = 'Quote only answers that read well in print and are fair to the speakers and hosts: never quote ' +
  'an answer that is unflattering to a speaker or host or contains a personal aside (e.g. "can\'t remember her name"); ' +
  'cite or summarise it instead, or leave it out. A highlighted quote must not repeat a quote already used in the text.';

const NAMING_RULE = 'Refer to the tour only by its city and dates (e.g. “the Fulbright Study Tour to Brussels ' +
  'in September 2026”); it has no other name.';

const CITATION_RULE =
  'Cite your sources: every item of the material carries an id in square brackets (T = tour facts, V = confirmed ' +
  'visits, G = agenda, F = feedback questions, Q/A = quotes and answers). End every ' +
  'sentence that states a fact, an impression or an assessment with the ids it rests on in double square brackets, ' +
  'placed after the full stop, e.g. "… on energy policy. [[V2, G1]]". A sentence no item supports must not be written. ' +
  'Quotes inserted with {{…}} markers are sourced automatically and need no citation. The citations become endnotes.';

/** Asks the AI to rewrite only the sentences with the flagged phrases; markers and citations stay as they are. */
export function revisionPrompt(d: Draft, findings: string[]): { system: string; prompt: string } {
  const system = `You edit report drafts for the Fulbright alumni association. ${STYLE_RULE} Answer with JSON only.`;
  const prompt = `This draft uses words the editors rejected as exaggerated or AI-sounding: ${findings.map((f) => `“${f}”`).join(', ')}.\n` +
    'Rewrite only the sentences that contain them, in plain and concrete words; leave everything else exactly as it is. ' +
    'Keep every {{…}} quote marker and every [[…]] citation unchanged and in place, and do not add facts.\n' +
    `Return the complete draft in the same JSON structure:\n${JSON.stringify(d)}`;
  return { system, prompt };
}

/** A source the internal report may cite: `[[id]]` in the AI's text becomes an endnote with `text`. */
export interface Source { id: string; text: string }

/** Every source of a report, with the ids the prompts show. `answers`: the anonymous free-text answers are sources
 * too (internal report only: the publication report can never cite them). */
export function sources(facts: Facts, summary: Summary | undefined, answers: boolean): Source[] {
  const out: Source[] = [{ id: 'T', text: 'Tour record in Salesforce (city, dates, participants)' }];
  facts.visits.forEach((v, i) => out.push({ id: `V${i + 1}`, text: `Confirmed host visit in Salesforce: ${v.organization}` + (v.date ? `, ${isoDay(v.date, facts.timeZone)}` : '') + (v.speakers.length === 0 ? '' : `; speakers: ${v.speakers.join('; ')}`) }));
  facts.agenda.forEach((a, i) => out.push({ id: `G${i + 1}`, text: `Tour agenda: ${a.title}, ${isoDay(a.date, facts.timeZone)}` }));
  if (summary && summary.responseCount > 0) {
    summary.ratings.forEach((r, i) => out.push({ id: `F${i + 1}`, text: `Feedback form, question “${r.question}” (${r.count} answers)` }));
    summary.choices.forEach((c, i) => out.push({ id: `F${summary.ratings.length + i + 1}`, text: `Feedback form, question “${c.question}” (${c.total} answers)` }));
    for (const q of summary.quotes) out.push({ id: q.id, text: 'Feedback form: quote the respondent agreed to publish with their name' });
    if (answers) for (const a of summary.answers) out.push({ id: a.id, text: `Feedback form: anonymous answer to “${a.question}”` });
  }
  return out;
}

/** Ratings and choice counts of the feedback form. */
function figuresBlock(s: Summary, attendees?: number): string {
  let p = `\nAttendee feedback (${s.responseCount} responses`;
  if (attendees !== undefined && attendees > 0) {
    const rate = Math.round((s.responseCount / attendees) * 100);
    p += ` from ${attendees} participants, a response rate of ${rate}%`;
    if (rate < 50) p += ' — preliminary: few participants have answered so far';
  }
  p += '):\n';
  s.ratings.forEach((r, i) => { p += `[F${i + 1}] ${r.question}: average ${r.average.toFixed(1)} on a scale of ${r.low}–${r.high} (${r.count} answers)\n`; });
  s.choices.forEach((c, i) => { p += `[F${s.ratings.length + i + 1}] ${c.question}: ` + c.counts.map((x) => `${x.option} ${x.count}`).join(', ') + ` (of ${c.total})\n`; });
  return p;
}

/** The general mood of the feedback, without figures. Only positive ratings are passed on: the publication report
 * never reports negative feedback. */
function moodBlock(s: Summary): string {
  let p = "\nGeneral impression from the participants' feedback (background only):\n";
  for (const r of s.ratings) {
    const share = (r.average - r.low) / Math.max(1, r.high - r.low);
    if (share < 0.6) continue;
    p += `- ${r.question}: ` + (share >= 0.8 ? 'very positive' : 'positive') + '\n';
  }
  for (const c of s.choices) {
    if (c.counts.length === 0) continue;
    const top = c.counts.reduce((best, x) => (x.count > best.count ? x : best), c.counts[0]);
    p += `- ${c.question}: most often “${top.option}”\n`;
  }
  return p;
}

/** External report: preparation for publications such as FRANKLY: an article about the tour, its programme and the
 * participants' general impression. Only the quotes respondents agreed to publish, with their names. */
export function reportPrompt(facts: Facts, summary?: Summary): { system: string; prompt: string } {
  const system = 'You write articles for the Fulbright alumni association about its study tours, as preparation for publications ' +
    "such as the association's magazine FRANKLY. Engaging but factual magazine style, in English. The article is about " +
    'the tour — the places, institutions, speakers and conversations — and what it meant to the participants; it is ' +
    `not a feedback evaluation. ${NAMING_RULE} ${SOURCE_RULE}\n${STYLE_RULE}\n${SPEAKER_RULE}\nAnswer with JSON only.`;
  let p = factsBlock(facts, false);
  if (summary && summary.responseCount > 0) {
    p += moodBlock(summary);
    if (summary.quotes.length > 0) {
      p += '\nQuotes participants agreed to publish with their name. Use only quotes that are positive or appreciative; ' +
        'never use a quote that criticises, complains or is negative, not even in part. Refer to a quote ONLY by its marker, e.g. {{Q3}}, ' +
        'placed where the quote should appear; never retype, translate or paraphrase a quote, and do not add a name — ' +
        'the attribution is inserted automatically:\n';
      for (const q of summary.quotes) p += `${q.id}: ${q.text}\n`;
    }
  }
  p += '\nWrite the article (600–900 words): a title, a short lead paragraph, then 3–6 sections with headings ' +
    '(e.g. the programme and the visits day by day, highlights and encounters, what participants took away). ' +
    'Weave the most telling quotes into the text using their markers, and pick up to 3 further quotes to highlight ' +
    `separately (positive ones only, none already used in the text). ${QUOTE_RULE} Reflect the general impression in a sentence or two at most — no figures, ` +
    'averages, counts or percentages, and leave out organisational matters such as fees, transport, schedule or ' +
    'pacing. Never quote or report negative feedback, criticism or complaints from the survey; that belongs in the ' +
    'internal report only.\n' +
    'JSON: {"title": "...", "lead": "...", "sections": [{"heading": "...", "paragraphs": ["..."]}], "highlightQuotes": ["Q1"]}';
  return { system, prompt: p };
}

/** Internal report: the extended version of the publication article followed by the internal evaluation from ALL form
 * input with figures. Free-text answers are quoted anonymously ({{A…}}); only the publishable quotes carry a name. */
export function internalReportPrompt(facts: Facts, summary: Summary): { system: string; prompt: string } {
  const system = 'You write the internal edition of the report on a Fulbright alumni association study tour, for the organizing ' +
    'team and the board. It is the extended version of the published article: first the same engaging, factual ' +
    'account of the tour — the places, institutions, speakers and conversations, so a reader who was not there knows ' +
    'what was visited — then the internal evaluation: candid, analytical and constructive, with the figures; report ' +
    `criticism and minority views as honestly as praise. In English. ${NAMING_RULE} ${SOURCE_RULE} ` +
    `Never name a participant — not even one mentioned inside an answer.\n${STYLE_RULE}\n${SPEAKER_RULE}\nAnswer with JSON only.`;
  let p = factsBlock(facts, true) + figuresBlock(summary, facts.attendees);
  if (summary.quotes.length > 0) {
    p += '\nQuotes participants agreed to publish (their name is inserted automatically):\n';
    for (const q of summary.quotes) p += `${q.id}: ${q.text}\n`;
  }
  if (summary.answers.length > 0) {
    p += '\nAll free-text answers, anonymous, grouped by question:\n';
    let current = '';
    for (const a of summary.answers) {
      if (a.question !== current) { current = a.question; p += `\n“${a.question}”\n`; }
      p += `${a.id}: ${a.text}\n`;
    }
  }
  p += '\nWrite the internal report (1500–2500 words): a title and a short lead paragraph on the tour and the overall ' +
    'verdict. Then an executive summary for the board: 4–6 short bullet points (one or two sentences each) with the ' +
    'key facts and the main findings — overall satisfaction with the key figures, what worked best, the main ' +
    'criticism, and the most important recommendations for the next tour. No quote markers in the executive ' +
    'summary; it may cite sources. Then two parts, each as sections with headings:\n' +
    '1. The tour, as in the published article: the programme and the visits day by day — every confirmed visit with ' +
    'its institution, speakers and topics — highlights and encounters, and what participants took away. Use the ' +
    'tour facts here.\n' +
    '2. The evaluation: overall satisfaction with the figures, programme and visits (what resonated and why), ' +
    'organisation (schedule, transportation, site visits, pacing), engagement (alumni, institutions, young ' +
    'professionals), value for the participation fee, topics and ideas for the next tour, willingness to help ' +
    'organise (figures only), and a final section of concrete recommendations for the next tour as short action items.\n' +
    'Start each heading of part 2 with "Evaluation: ", e.g. "Evaluation: Organisation". ' +
    'Quote answers directly by placing their marker, e.g. {{A12}} or {{Q2}}, where the quote should appear; never ' +
    'retype, translate or paraphrase a quoted answer, and never add a name — the attribution is inserted automatically. ' +
    'Use the figures wherever they support a point, and state how many participants answered (e.g. "7 of 38 ' +
    'participants"); when the feedback is marked preliminary, say that the figures are based on the answers received ' +
    'so far and may change. Pick up to 5 further markers to highlight separately, none already quoted in the text. ' +
    `${QUOTE_RULE} ` +
    'An answer can also be cited as a source without quoting it, e.g. [[A4, A9]].\n' +
    `${CITATION_RULE}\n` +
    'JSON: {"title": "...", "lead": "...", "executiveSummary": ["..."], "sections": [{"heading": "...", "paragraphs": ["..."]}], "highlightQuotes": ["A1"]}';
  return { system, prompt: p };
}

export const INTERNAL_BANNER = 'INTERNAL — NOT FOR PUBLICATION. Contains all attendee feedback (anonymised); do not forward outside the organizing team.';
