import { AppError, HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { DEFAULT_TIME_ZONE, daysBetween, formatDay, formatIso, wallOfDay } from '../core/agendaFromVisits';

/**
 * Google Forms v1 (REST; covered by the Drive scope) and the auto-fill of the feedback form template
 * (port of Logic/FormAutoFill.swift).
 */

type Json = Record<string, any>;

const API = 'https://forms.googleapis.com/v1/forms';

export class GoogleForms {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post', path: string, body?: unknown, tolerate = false): Json {
    const r = this.p.http({
      url: `${API}/${path}`, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status === 403 && (r.body.includes('SERVICE_DISABLED') || r.body.includes('has not been used'))) {
      throw new AppError('The Google Forms API is not enabled in the Google Cloud project: enable it under APIs & Services → Library.');
    }
    if (r.status >= 400) {
      if (tolerate) return {};
      throw new HttpError('Google Forms', r.status, readableError(r.body));
    }
    return r.body ? (JSON.parse(r.body) as Json) : {};
  }

  /** A form's structure (title, questions, responder link). */
  get(id: string): Json { return this.call('get', encodeURIComponent(id)); }

  /** Sets the title respondents see (null keeps it) and makes sure the form is published and accepting responses. */
  prepare(id: string, title: string | null): void {
    if (title !== null) this.call('post', `${encodeURIComponent(id)}:batchUpdate`, { requests: [{ updateFormInfo: { info: { title }, updateMask: 'title' } }] });
    // forms created before Google's publish settings existed reject this call: they are always published
    this.call('post', `${encodeURIComponent(id)}:setPublishSettings`,
      { publishSettings: { publishState: { isPublished: true, isAcceptingResponses: true } }, updateMask: 'publishState' }, true);
  }

  /** Applies Forms API requests (createItem, updateItem, deleteItem, updateFormInfo) in one batch. */
  update(id: string, requests: Json[]): void {
    if (requests.length === 0) return;
    this.call('post', `${encodeURIComponent(id)}:batchUpdate`, { requests, includeFormInResponse: false });
  }

  /** All responses of a form (raw API objects). */
  responses(id: string): Json[] {
    const all: Json[] = [];
    let token = '';
    for (let guard = 0; guard < 50; guard++) {
      const page = this.call('get', `${encodeURIComponent(id)}/responses?pageSize=5000${token ? `&pageToken=${encodeURIComponent(token)}` : ''}`);
      all.push(...((page.responses as Json[] | undefined) ?? []));
      token = typeof page.nextPageToken === 'string' ? page.nextPageToken : '';
      if (!token) break;
    }
    return all;
  }
}

// MARK: Form auto-fill

/**
 * Fills a tour's copy of the feedback form template from the tour: text placeholders ({{city}}, {{tour}} …) everywhere,
 * and lists, one grid row or one question per visit or session.
 *
 * Placeholders in the template:
 * - `{{city}}`, `{{tour}}`, `{{year}}`, `{{dates}}`, `{{start}}`, `{{end}}`: replaced in the form title and description,
 *   question titles and descriptions, answer options, grid rows and columns, section headers.
 * - `{{visits}}` / `{{sessions}}` in the title of a grid question: its rows become the confirmed host visits / the
 *   public agenda sessions (other than visits). The marker is removed from the title.
 * - `{{visit}}` / `{{session}}` in the title of any other question: the question is repeated once per visit / session.
 * - `{{agenda}}`, `{{visits}}` or `{{sessions}}` as an answer option of a choice question: the option becomes one
 *   option per entry ("Wednesday: Example Ministry"); `{{agenda}}` = visits and public sessions in order of time.
 */
export interface FormValues { text: Record<string, string>; visits: string[]; sessions: string[]; agenda: string[] }

export interface FormPlan {
  requests: Json[];
  /** What was filled, for the confirmation message. */
  filled: string[];
  /** List placeholders found, but there is nothing to fill in yet (e.g. no confirmed visits). */
  waiting: string[];
}

type Token = 'visits' | 'sessions' | 'agenda' | 'visit' | 'session';
type Mode = 'grid' | 'repeated' | 'options';

const LISTS: Token[] = ['visits', 'sessions', 'agenda'];
const entriesOf = (t: Token, v: FormValues): string[] => (t === 'visits' || t === 'visit' ? v.visits : t === 'sessions' || t === 'session' ? v.sessions : v.agenda);
const nounOf = (t: Token): string => (t === 'visits' || t === 'visit' ? 'visits' : t === 'sessions' || t === 'session' ? 'sessions' : 'visits and sessions');
const marker = (t: Token): string => `{{${t}}}`;

/** Text and list values for a tour: confirmed visits ("Wednesday: Example Ministry") and public sessions. */
export function formValues(tourName: string, city: string, start: string, end: string, visits: { name: string; date?: string }[], sessions: { title: string; date: string }[], tz: string = DEFAULT_TIME_ZONE): FormValues {
  const s = wallOfDay(start), e = wallOfDay(end);
  const full = (day: string) => formatDay(day, 'd MMMM yyyy');
  const sameMonth = s.year === e.year && s.month === e.month;
  const dates = daysBetween(start, end) === 0 ? full(start) : sameMonth ? `${s.day}–${full(end)}` : `${formatDay(start, 'd MMMM')} – ${full(end)}`;
  const text = { city, tour: tourName, year: String(s.year), dates, start: full(start), end: full(end) };
  const label = (name: string, date?: string) => (date ? `${formatIso(date, tz, 'EEEE')}: ${name}` : name);
  const all = [...visits.map((v) => ({ l: label(v.name, v.date), t: v.date ? Date.parse(v.date) : Infinity })), ...sessions.map((x) => ({ l: label(x.title, x.date), t: Date.parse(x.date) }))]
    .sort((a, b) => a.t - b.t).map((x) => x.l);
  return { text, visits: visits.map((v) => label(v.name, v.date)), sessions: sessions.map((x) => label(x.title, x.date)), agenda: all };
}

/** "{{ City }}" → "{{city}}" so spacing and case in the template do not matter. */
const normalize = (s: string): string => (s.includes('{{') ? s.replace(/\{\{\s*([A-Za-z]+)\s*\}\}/g, (_m, n: string) => `{{${n.toLowerCase()}}}`) : s);
const cleanText = (s: string): string => s.replace(/\s{2,}/g, ' ').replace(/^[\s:–-]+|[\s:–-]+$/g, '');
const replaceAll = (s: string, from: string, to: string): string => s.split(from).join(to);
const stripToken = (s: string, t: Token): string => replaceAll(normalize(s), marker(t), '');
const replaceToken = (s: string, t: Token, v: string): string => replaceAll(normalize(s), marker(t), v);

function fillText(s: string, v: FormValues): string {
  let out = normalize(s);
  for (const [k, val] of Object.entries(v.text)) out = replaceAll(out, `{{${k}}}`, val);
  return out;
}
const hasTextIn = (s: string, v: FormValues): boolean => { const n = normalize(s); return Object.keys(v.text).some((k) => n.includes(`{{${k}}}`)); };

const TEXT_KEYS = ['title', 'description', 'value', 'lowLabel', 'highLabel'];

function strings(item: Json): string[] {
  const out: string[] = [];
  const walk = (a: any) => {
    if (Array.isArray(a)) a.forEach(walk);
    else if (a && typeof a === 'object') {
      for (const [k, v] of Object.entries(a)) { if (TEXT_KEYS.includes(k) && typeof v === 'string') out.push(v); else walk(v); }
    }
  };
  walk(item);
  return out;
}
const itemHasText = (item: Json, v: FormValues): boolean => hasTextIn(strings(item).join(' '), v);

/** Replaces the text placeholders in every user-visible text of an item (returns a copy). */
function fillItem(item: Json, v: FormValues): Json {
  const walk = (a: any): any => {
    if (Array.isArray(a)) return a.map(walk);
    if (a && typeof a === 'object') {
      const r: Json = {};
      for (const [k, val] of Object.entries(a)) r[k] = TEXT_KEYS.includes(k) && typeof val === 'string' ? fillText(val, v) : walk(val);
      return r;
    }
    return a;
  };
  return walk(item);
}

/** A template item as a new item: without item and question ids. */
function withoutIds(item: Json): Json {
  const walk = (a: any): any => {
    if (Array.isArray(a)) return a.map(walk);
    if (a && typeof a === 'object') {
      const r: Json = {};
      for (const [k, val] of Object.entries(a)) if (k !== 'itemId' && k !== 'questionId') r[k] = walk(val);
      return r;
    }
    return a;
  };
  return walk(item);
}

const isGrid = (item: Json): boolean => item.questionGroupItem?.grid !== undefined;
const isChoice = (item: Json): boolean => item.questionItem?.question?.choiceQuestion !== undefined;
const update = (item: Json, index: number): Json => ({ updateItem: { item, location: { index }, updateMask: '*' } });

/** The list marker of an item: grid titles take {{visits}}/{{sessions}}/{{agenda}}, answer options of choice questions
 * the same, other question titles {{visit}}/{{session}}. */
function markerIn(item: Json): { token: Token; mode: Mode } | undefined {
  const text = normalize(`${item.title ?? ''} ${item.description ?? ''}`);
  if (isGrid(item)) { const t = LISTS.find((x) => text.includes(marker(x))); return t ? { token: t, mode: 'grid' } : undefined; }
  if (!item.questionItem) return undefined;
  if (isChoice(item)) {
    const options = ((item.questionItem.question.choiceQuestion.options as Json[] | undefined) ?? []).filter((o) => typeof o.value === 'string').map((o) => normalize(o.value).trim());
    const t = LISTS.find((x) => options.includes(marker(x)));
    if (t) return { token: t, mode: 'options' };
  }
  const t = (['visit', 'session'] as Token[]).find((x) => text.includes(marker(x)));
  return t ? { token: t, mode: 'repeated' } : undefined;
}

interface Known { token: Token; mode: Mode; item: Json; title: string; regex?: RegExp; matches(other: Json): boolean }

function templateLists(template: Json | undefined, v: FormValues): Known[] {
  if (!template) return [];
  const out: Known[] = [];
  for (const item of (template.items as Json[] | undefined) ?? []) {
    const m = markerIn(item);
    if (!m) continue;
    const filledTitle = fillText(String(item.title ?? ''), v);
    if (m.mode !== 'repeated') {
      const title = cleanText(stripToken(filledTitle, m.token));
      out.push({ ...m, item, title, matches: (o) => (m.mode === 'grid' ? isGrid(o) : isChoice(o)) && cleanText(String(o.title ?? '')) === title });
    } else {
      const pattern = filledTitle.split(marker(m.token)).map((p) => p.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('.+');
      const regex = new RegExp(`^${pattern}$`, 's');
      out.push({ ...m, item, title: '', regex, matches: (o) => !isGrid(o) && regex.test(String(o.title ?? '')) });
    }
  }
  return out;
}

/** `form`: the tour's copy (forms.get). `template`: the template (forms.get), used to find questions filled earlier,
 * whose markers are gone. */
export function planFormFill(form: Json, template: Json | undefined, v: FormValues): FormPlan {
  const plan: FormPlan = { requests: [], filled: [], waiting: [] };
  const items = (form.items as Json[] | undefined) ?? [];
  // form title and description
  const info = (form.info ?? {}) as Json;
  const infoUpdate: Json = {}, mask: string[] = [];
  for (const key of ['title', 'description']) {
    if (typeof info[key] === 'string' && hasTextIn(info[key], v)) { infoUpdate[key] = fillText(info[key], v); mask.push(key); }
  }
  // groups of items to replace, found by marker or by comparing with the template
  interface Op { first: number; last: number; token: Token; mode: Mode; base: Json }
  const ops: Op[] = [];
  const known = templateLists(template, v);
  let i = 0;
  while (i < items.length) {
    const item = items[i];
    const m = markerIn(item);
    if (m) { ops.push({ first: i, last: i, ...m, base: item }); i += 1; continue; }
    const k = known.find((x) => x.matches(item));
    if (k) {
      let last = i;
      if (k.mode === 'repeated') while (last + 1 < items.length && k.matches(items[last + 1])) last += 1;
      ops.push({ first: i, last, token: k.token, mode: k.mode, base: k.item });
      i = last + 1; continue;
    }
    i += 1;
  }
  // bottom-up, so the indices of items above stay valid within one batch
  const requests: Json[] = [];
  const covered = new Set<number>();
  for (const op of [...ops].sort((a, b) => b.first - a.first)) {
    for (let n = op.first; n <= op.last; n++) covered.add(n);
    const entries = entriesOf(op.token, v);
    const label = cleanText(stripToken(fillText(String(op.base.title ?? ''), v), op.token));
    if (entries.length === 0) {
      plan.waiting.push(`“${label}” — no ${nounOf(op.token)} yet`);
      // still fill the text placeholders of a marked item
      if (op.first === op.last && itemHasText(items[op.first], v)) requests.push(update(fillItem(items[op.first], v), op.first));
      continue;
    }
    if (op.mode === 'options') {
      const item = fillItem(items[op.first], v);
      item.title = cleanText(String(item.title ?? ''));
      const source = fillItem(op.base, v);   // template options (with the marker), filled
      const choice = item.questionItem?.question?.choiceQuestion;
      if (choice) {
        const templateOptions = ((source.questionItem?.question?.choiceQuestion?.options as Json[] | undefined) ?? []);
        choice.options = templateOptions.flatMap((o) => (typeof o.value === 'string' && normalize(o.value).trim() === marker(op.token) ? entries.map((e) => ({ value: e })) : [o]));
      }
      requests.push(update(item, op.first));
      plan.filled.push(`Answers of “${label}”: ${entries.length} ${nounOf(op.token)}`);
    } else if (op.mode === 'grid') {
      const item = fillItem(items[op.first], v);
      item.title = cleanText(stripToken(String(item.title ?? ''), op.token));
      const group = item.questionGroupItem;
      if (group) {
        const required = group.questions?.[0]?.required === true;
        group.questions = entries.map((e) => ({ required, rowQuestion: { title: e } }));
      }
      requests.push(update(item, op.first));
      plan.filled.push(`Grid “${label}”: ${entries.length} ${nounOf(op.token)}`);
    } else {
      for (let idx = op.last; idx >= op.first; idx--) requests.push({ deleteItem: { location: { index: idx } } });
      const base = withoutIds(fillItem(op.base, v));
      entries.forEach((e, k) => {
        const item: Json = JSON.parse(JSON.stringify(base));
        item.title = replaceToken(String(item.title ?? ''), op.token, e);
        if (typeof item.description === 'string') item.description = replaceToken(item.description, op.token, e);
        requests.push({ createItem: { item, location: { index: op.first + k } } });
      });
      plan.filled.push(`Question “${label}”: ${entries.length}× (one per ${nounOf(op.token).replace(/s$/, '')})`);
    }
  }
  // remaining items with text placeholders only
  const textUpdates: Json[] = [];
  items.forEach((item, idx) => { if (!covered.has(idx) && itemHasText(item, v)) textUpdates.push(update(fillItem(item, v), idx)); });
  if (textUpdates.length > 0) plan.filled.push(`${textUpdates.length} question${textUpdates.length === 1 ? '' : 's'} with tour details`);
  // text updates keep indices, list operations change them: text first
  plan.requests = [...(mask.length === 0 ? [] : [{ updateFormInfo: { info: infoUpdate, updateMask: mask.join(',') } }]), ...textUpdates, ...requests];
  if (mask.length > 0) plan.filled.unshift('Form ' + mask.join(' and '));
  return plan;
}
