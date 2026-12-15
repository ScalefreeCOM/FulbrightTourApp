/**
 * Email assistant, pure logic and prompts. Port of Assistant.swift (triage rules, prompts, sign-off), MailComposer.swift
 * and MailBody / MailMessage from GoogleClient.swift. No platform access here: everything is plain data and strings.
 * Mail texts only ever live in memory for the duration of a request.
 */

// MARK: Types

export type SenderKind = 'Official' | 'Attendee' | 'Team' | 'Unknown';

/** A message as the assistant needs it. `date` is ISO 8601 (UTC). JSON-safe. */
export interface MailMessage {
  id: string;
  threadId: string;
  from: string;
  to: string;
  cc: string;
  subject: string;
  date: string;
  snippet: string;
  body: string;
  labelIds: string[];
  rfcMessageId: string;
  references: string;
}

/** A Salesforce record found for a sender address. */
export interface SenderMatch {
  kind: 'user' | 'contact' | 'lead';
  id: string;
  name: string;
  accountId?: string;
  accountName?: string;
  greeting?: string;
}

export interface SenderIdentity { kind: SenderKind; record?: SenderMatch; source: string }

export interface MailTriage {
  relatedToTour: boolean;
  senderType: 'attendee' | 'official' | 'other';
  importance: 'high' | 'normal' | 'low';
  needsReply: boolean;
  topic: string;
  reason: string;
  firstName?: string | null;
  lastName?: string | null;
  organization?: string | null;
  jobTitle?: string | null;
  vip?: boolean;
  greeting?: string | null;
}

export interface DraftReply { subject?: string; body: string; confident: boolean; missingInfo?: string[] }

/** What the model is told about the tour. */
export interface TourContext {
  name: string;
  city: string;
  /** "YYYY-MM-DD" */
  start: string;
  end: string;
  agenda?: { start: string; title: string; location?: string }[];
}

export interface AssistantSettings { tone: string; urgentKeywords: string[] }

export const DEFAULT_ASSISTANT: AssistantSettings = {
  tone: 'friendly, concise, professional',
  urgentKeywords: ['urgent', 'dringend', 'deadline', 'frist', 'cancel', 'absage', 'visa', 'security', 'sicherheit', 'passport', 'reisepass', 'complaint'],
};

export const TEAM_NAME = 'The Fulbright Study Tour Team';

// MARK: Addresses (own small helpers)

export function isValidEmail(s: string): boolean {
  return /^[A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$/.test(s);
}

/** The bare address of `"Name" <a@b.c>`, lower case. */
export function addressOf(header: string): string {
  const l = header.lastIndexOf('<');
  const r = header.lastIndexOf('>');
  if (l >= 0 && r > l) return header.slice(l + 1, r).trim().toLowerCase();
  return header.trim().toLowerCase();
}

export function displayNameOf(header: string): string {
  const l = header.lastIndexOf('<');
  if (l >= 0) {
    const n = header.slice(0, l).trim().replace(/^"+|"+$/g, '').trim();
    if (n) return n;
  }
  return addressOf(header);
}

/** Splits a To/Cc header at commas outside quotes. */
export function splitHeader(header: string): string[] {
  const parts: string[] = [];
  let cur = '';
  let quoted = false;
  for (const ch of header) {
    if (ch === '"') quoted = !quoted;
    if (ch === ',' && !quoted) { parts.push(cur); cur = ''; } else cur += ch;
  }
  parts.push(cur);
  return parts.map((p) => p.trim()).filter(Boolean);
}

export function addressesOf(header: string): string[] {
  return splitHeader(header).map(addressOf).filter(isValidEmail);
}

export const domainOf = (address: string): string => {
  const i = address.lastIndexOf('@');
  return i >= 0 ? address.slice(i + 1).toLowerCase() : '';
};

// MARK: Rules

/** Masks long alphanumeric tokens with several digits (passport/ID/phone/IBAN-like) before text goes to the AI. */
export function redact(s: string): string {
  return s.replace(/\b(?=[A-Z0-9]*\d[A-Z0-9]*\d[A-Z0-9]*\d[A-Z0-9]*\d)[A-Z0-9]{6,}\b/gi, '[REDACTED]');
}

export function isAutomated(address: string): boolean {
  const a = address.toLowerCase();
  return ['noreply', 'no-reply', 'donotreply', 'do-not-reply', 'mailer-daemon', 'postmaster', 'notifications@', 'bounce'].some((x) => a.includes(x));
}

export function hasUrgentKeyword(m: Pick<MailMessage, 'subject' | 'snippet'>, keywords: string[]): boolean {
  const text = `${m.subject} ${m.snippet}`.toLowerCase();
  return keywords.some((k) => k !== '' && text.includes(k.toLowerCase()));
}

export interface HostInfo { emails: Set<string>; domains: Set<string> }

/** Who wrote? Deterministic, before any AI. */
export function identify(address: string, matches: SenderMatch[], hosts: HostInfo): SenderIdentity {
  const a = address.toLowerCase();
  if (matches.some((x) => x.kind === 'user')) return { kind: 'Team', source: 'team member' };
  const c = matches.find((x) => x.kind === 'contact');
  if (c) return { kind: 'Official', record: c, source: 'contact in the database' };
  if (hosts.emails.has(a)) return { kind: 'Official', source: 'Host contact' };
  const d = domainOf(a);
  if (d && hosts.domains.has(d)) return { kind: 'Official', source: 'Host email domain' };
  const l = matches.find((x) => x.kind === 'lead');
  if (l) return { kind: 'Attendee', record: l, source: 'member in the database' };
  return { kind: 'Unknown', source: 'not in the database' };
}

export interface RuleResult { automated: boolean; urgent: boolean; important: boolean; skipAi: boolean }

/** Step 1 of the scan: what the rules alone decide. Team mail and automated senders never go to the AI. */
export function classifyByRules(m: MailMessage, identity: SenderIdentity, keywords: string[]): RuleResult {
  const automated = isAutomated(addressOf(m.from));
  const urgent = hasUrgentKeyword(m, keywords);
  return { automated, urgent, important: identity.kind === 'Official' || urgent, skipAi: identity.kind === 'Team' || automated };
}

/** A draft is made for mail that needs a reply, is about the tour (or from someone known) and is not answered yet. */
export function wantsDraft(identity: SenderIdentity, triage: MailTriage | undefined, answered: boolean, hasDraft: boolean): boolean {
  if (answered || hasDraft || identity.kind === 'Team' || !triage) return false;
  return triage.needsReply && (triage.relatedToTour || identity.kind !== 'Unknown');
}

/** The thread holds a message of the user's own (label SENT) that is not older than this mail. */
export function answeredByThread(thread: { id: string; labelIds: string[]; internalDate: number }[], messageId: string): boolean {
  const me = thread.find((t) => t.id === messageId);
  const since = me?.internalDate ?? 0;
  return thread.some((t) => t.id !== messageId && t.labelIds.includes('SENT') && t.internalDate >= since);
}

// MARK: Tour context and prompts

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

export function longDate(day: string): string {
  const m = day.match(/^(\d{4})-(\d{2})-(\d{2})/);
  return m ? `${parseInt(m[3], 10)} ${MONTHS[parseInt(m[2], 10) - 1]} ${m[1]}` : day;
}

export function tourContext(t: TourContext, knowledgeBase = ''): string {
  let s = `Study tour: ${t.name}\n${t.city ? `City: ${t.city}\n` : ''}${t.start ? `Dates: ${longDate(t.start)} – ${longDate(t.end)}\n` : ''}`;
  const items = [...(t.agenda ?? [])].sort((a, b) => a.start.localeCompare(b.start));
  if (items.length) s += '\nAgenda:\n' + items.map((i) => `- ${i.start.replace('T', ' ').slice(0, 16)}: ${i.title}${i.location ? ` @ ${i.location}` : ''}`).join('\n');
  if (knowledgeBase) s += `\n\nKnowledge base (confirmed facts for all study tours):\n${knowledgeBase.slice(0, 20000)}`;
  return s;
}

export function triagePrompt(m: MailMessage, identity: SenderIdentity, tour: TourContext): { system: string; prompt: string } {
  const system = `You triage the mailbox of a member of the volunteer team that organises Fulbright study tours.
Senders are either attendees/participants of a study tour, officials of institutions the tour visits (or their assistants), team members, or unrelated (newsletters, spam, other topics).
Respond ONLY with JSON matching:
{"relatedToTour": bool, "senderType": "attendee"|"official"|"other", "importance": "high"|"normal"|"low",
 "needsReply": bool, "topic": string (max 8 words), "reason": string (max 25 words),
 "firstName": string|null, "lastName": string|null, "organization": string|null, "jobTitle": string|null,
 "vip": bool, "greeting": string|null}
importance=high for: anything from officials or their offices, deadlines, security/visa/registration requirements from hosts, cancellations, schedule changes, complaints, emergencies.
Extract the sender's name, organisation and job title from the signature if present.
vip=true only if the sender personally holds an official role (e.g. ambassador, minister, member of parliament, commissioner, director-general, head of unit, mayor) or is the person the group visits or meets. vip=false for assistants, secretaries, office or protocol staff writing on someone's behalf, attendees and everyone else.
greeting = the salutation for a letter to the sender, matching the language and formality of their email and ending with a colon in English or a comma in German, e.g. "Dear Jane:", "Dear Ms. Doe:", "Sehr geehrter Herr Doe,".`;
  const body = stripQuoted(m.body).slice(0, 6000);
  const prompt = `Known context: sender lookup = ${identity.kind} (${identity.source}).
${tourContext(tour).slice(0, 3000)}

--- EMAIL ---
From: ${m.from}
Subject: ${m.subject}
Date: ${m.date}

${redact(body)}`;
  return { system, prompt };
}

export interface ReplyPromptOptions {
  sender: SenderKind;
  greeting?: string;
  signOffName: string;
  signOffFullName: string;
  tour: TourContext;
  knowledgeBase: string;
  settings: AssistantSettings;
}

/** Members are signed with the first name; officials with the full name unless the thread shows first-name terms. */
export function replyPrompt(m: MailMessage, o: ReplyPromptOptions): { system: string; prompt: string } {
  const closing = 'End the body with a closing in the language of the email (e.g. "Best regards," or "Viele Grüße,")';
  let closingRule: string;
  if (!o.signOffName) closingRule = 'End the body with a closing such as "Best regards,".';
  else if (o.sender === 'Official' && o.signOffFullName && o.signOffFullName !== o.signOffName) {
    closingRule = `${closing} and the full name "${o.signOffFullName}" on the next line. Only if the earlier messages in this thread show that the official and the writer are on first-name terms (the official addresses them by first name, or earlier replies were signed "${o.signOffName}"), sign with "${o.signOffName}" instead.`;
  } else closingRule = `${closing} and the name "${o.signOffName}" on the next line.`;
  const g = (o.greeting ?? '').trim();
  const greetingRule = g
    ? `Start the body with exactly this greeting line: "${g}"`
    : 'Start the body with a greeting line that fits the sender and the language, e.g. "Dear Jane," or "Dear Ms. Doe,".';
  const who = o.sender === 'Official'
    ? 'an official of an institution the tour visits, or their office. Write formally and respectfully, address them with their title, and do not commit the team to anything that is not in the tour context.'
    : o.sender === 'Attendee' ? 'an attendee of the study tour.' : 'someone writing about the study tour (not yet known in Salesforce).';
  const system = `You draft replies to emails on behalf of the volunteer team that organises a Fulbright study tour. A team member reviews and sends every draft. The sender is ${who}
Tone: ${o.settings.tone}. Reply in the language of the incoming email.
Use ONLY facts from the tour context. Never invent dates, times, places, prices or promises.
If the answer needs information you do not have, set "confident" to false, list it in "missingInfo", and put a placeholder like [CHECK: what is missing] in the body.
Never ask anyone to send passport numbers or other ID data by email.
${greetingRule}
${closingRule} Do not add anything after the name.
Respond ONLY with JSON: {"subject": string, "body": string, "confident": bool, "missingInfo": [string]}`;
  const parts = splitBody(m.body);
  const history = o.sender === 'Official' ? parts.quoted.slice(0, 4000) : '';
  const label = o.sender === 'Official' ? 'OFFICIAL' : o.sender === 'Attendee' ? 'ATTENDEE' : 'SENDER';
  const prompt = `TOUR CONTEXT:
${tourContext(o.tour, o.knowledgeBase)}

--- EMAIL FROM ${label} ---
From: ${displayNameOf(m.from)}
Subject: ${m.subject}

${redact(parts.new.slice(0, 6000))}${history ? `\n\n--- EARLIER MESSAGES IN THIS THREAD ---\n${redact(history)}` : ''}`;
  return { system, prompt };
}

// MARK: Parsing and drafting helpers

export function replySubject(original: string): string {
  const l = original.toLowerCase();
  return l.startsWith('re:') || l.startsWith('aw:') ? original : `Re: ${original}`;
}

export const signOff = (name: string): string => `Best regards,\n${name}`;

/** First name for the sign-off; the team if the user is unknown. */
export function signOffName(userName?: string | null): string {
  const first = (userName ?? '').trim().split(/\s+/)[0] ?? '';
  return first || TEAM_NAME;
}

export function signOffFullName(userName?: string | null): string {
  const n = (userName ?? '').trim();
  return n || TEAM_NAME;
}

/** A draft ends with a closing and the writer's name (the model sometimes leaves it out). */
export function ensureSignOff(body: string, name: string, accept: string[] = []): string {
  const trimmed = body.trim();
  const tail = trimmed.split('\n').slice(-3).map((l) => l.trim());
  return tail.some((l) => [name, ...accept].includes(l)) ? trimmed : `${trimmed}\n\n${signOff(name)}`;
}

/** "Reply all" CCs: original To and Cc without the sender and the user's own mailbox. */
export function replyCC(m: MailMessage, ownAddress: string): string[] {
  const seen = new Set([addressOf(m.from), ownAddress.toLowerCase()]);
  return [...addressesOf(m.to), ...addressesOf(m.cc)].filter((a) => (seen.has(a) ? false : (seen.add(a), true)));
}

export function defaultGreeting(suggested: string | null | undefined, firstName: string): string {
  const g = (suggested ?? '').trim();
  if (g) return g.slice(0, 100);
  return firstName ? `Dear ${firstName}:` : 'To whom it may concern:';
}

function two(n: number): string { return n < 10 ? `0${n}` : String(n); }

/** The reply as drafted: text (ending with the sign-off), the user's Gmail signature, the quoted original. */
export function composeDraftBody(reply: string, signature: string, original: MailMessage): string {
  const quoted = stripQuoted(original.body).split('\n').slice(0, 40).map((l) => `> ${l}`).join('\n');
  const d = new Date(original.date);
  const when = Number.isNaN(d.getTime()) ? original.date
    : `${d.getUTCDate()} ${MONTHS[d.getUTCMonth()].slice(0, 3)} ${d.getUTCFullYear()}, ${two(d.getUTCHours())}:${two(d.getUTCMinutes())} UTC`;
  const sig = signature.trim();
  return `${reply.trim()}${sig ? `\n\n${sig}` : ''}\n\nOn ${when}, ${displayNameOf(original.from)} wrote:\n${quoted}`;
}

/** Validates the model's JSON for the triage; anything unusable gives undefined. */
export function parseTriage(obj: unknown): MailTriage | undefined {
  if (typeof obj !== 'object' || obj === null) return undefined;
  const o = obj as Record<string, unknown>;
  if (typeof o.relatedToTour !== 'boolean' || typeof o.needsReply !== 'boolean') return undefined;
  const importance = o.importance === 'high' || o.importance === 'low' ? o.importance : 'normal';
  const senderType = o.senderType === 'attendee' || o.senderType === 'official' ? o.senderType : 'other';
  const s = (v: unknown) => (typeof v === 'string' ? v : '');
  const n = (v: unknown) => (typeof v === 'string' && v.trim() ? v : null);
  return {
    relatedToTour: o.relatedToTour, senderType, importance, needsReply: o.needsReply, topic: s(o.topic).slice(0, 120), reason: s(o.reason).slice(0, 300),
    firstName: n(o.firstName), lastName: n(o.lastName), organization: n(o.organization), jobTitle: n(o.jobTitle),
    vip: o.vip === true, greeting: n(o.greeting),
  };
}

export function parseDraft(obj: unknown): DraftReply | undefined {
  if (typeof obj !== 'object' || obj === null) return undefined;
  const o = obj as Record<string, unknown>;
  if (typeof o.body !== 'string' || o.body.trim() === '') return undefined;
  return {
    subject: typeof o.subject === 'string' ? o.subject : undefined,
    body: o.body,
    confident: o.confident === true,
    missingInfo: Array.isArray(o.missingInfo) ? o.missingInfo.filter((x): x is string => typeof x === 'string') : [],
  };
}

export function draftStatus(d: DraftReply): string {
  return d.confident && (d.missingInfo ?? []).length === 0 && !d.body.includes('[CHECK')
    ? 'Draft ready: review and send from Gmail' : 'Draft ready: fill in the [CHECK] parts before sending';
}

// MARK: Mail bodies

export function stripHtml(html: string): string {
  let s = html.replace(/<br\s*\/?>/gi, '\n').replace(/<\/p>/gi, '\n\n');
  s = s.replace(/<\/div>\s*<div[^>]*>/gi, '\n').replace(/<\/?div[^>]*>/gi, '\n');
  s = s.replace(/<a\s[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/gi, (_m, url: string, text: string) => {
    const plain = text.replace(/<[^>]+>/g, '').trim();
    const bare = url.replace('mailto:', '');
    return !plain || plain === url || plain === bare ? bare : `${plain} (${bare})`;
  });
  s = s.replace(/<style[\s\S]*?<\/style>/gi, '').replace(/<[^>]+>/g, '');
  for (const [k, v] of [['&nbsp;', ' '], ['&lt;', '<'], ['&gt;', '>'], ['&quot;', '"'], ['&#39;', "'"], ['&amp;', '&']] as const) s = s.split(k).join(v);
  s = s.replace(/\n[ \t]+/g, '\n').replace(/\n{3,}/g, '\n\n');
  return s.trim();
}

/** Splits a mail into the new text and the quoted earlier messages ("On … wrote:", Outlook blocks, "> " lines). */
export function splitBody(body: string): { new: string; quoted: string } {
  const all = body.split('\n');
  const lines: string[] = [];
  let cut = -1;
  for (let n = 0; n < all.length; n++) {
    const t = all[n].trim();
    if (t.startsWith('>')) continue;
    if ((t.startsWith('On ') && t.endsWith('wrote:')) || (t.startsWith('Am ') && /\bschrieb\b.*:$/.test(t))
      || t.startsWith('-----Original Message') || t.startsWith('-----Ursprüngliche Nachricht') || isOutlookHeader(all, n)) { cut = n; break; }
    lines.push(all[n]);
  }
  const quoted = cut >= 0 ? all.slice(cut).join('\n').trim() : all.filter((l) => l.trim().startsWith('>')).join('\n');
  return { new: lines.join('\n').trim(), quoted };
}

function isOutlookHeader(lines: string[], n: number): boolean {
  const t = lines[n].trim().replace(/\*/g, '');
  if (!(t.startsWith('From:') || t.startsWith('Von:'))) return false;
  return lines.slice(n + 1, Math.min(n + 4, lines.length)).some((l) => {
    const s = l.trim().replace(/\*/g, '');
    return ['Sent:', 'Gesendet:', 'Date:', 'Datum:'].some((p) => s.startsWith(p));
  });
}

export const stripQuoted = (body: string): string => splitBody(body).new;

// MARK: Bytes and base64 (Apps Script has neither TextEncoder nor btoa)

const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

export function utf8Bytes(s: string): number[] {
  const out: number[] = [];
  for (const ch of s) {
    const c = ch.codePointAt(0)!;
    if (c < 0x80) out.push(c);
    else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
    else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
  }
  return out;
}

/** UTF-8 → string; null when the bytes are not valid UTF-8. */
export function decodeUtf8(bytes: number[]): string | null {
  let out = '';
  for (let i = 0; i < bytes.length;) {
    const b = bytes[i];
    let n = 0, c = 0;
    if (b < 0x80) { out += String.fromCharCode(b); i++; continue; }
    if (b >= 0xc2 && b < 0xe0) { n = 1; c = b & 0x1f; } else if (b >= 0xe0 && b < 0xf0) { n = 2; c = b & 0x0f; } else if (b >= 0xf0 && b < 0xf5) { n = 3; c = b & 0x07; } else return null;
    for (let k = 1; k <= n; k++) {
      const x = bytes[i + k];
      if (x === undefined || (x & 0xc0) !== 0x80) return null;
      c = (c << 6) | (x & 63);
    }
    out += String.fromCodePoint(c);
    i += n + 1;
  }
  return out;
}

export function base64Encode(bytes: number[]): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += 3) {
    const [a, b, c] = [bytes[i], bytes[i + 1], bytes[i + 2]];
    out += B64[a >> 2] + B64[((a & 3) << 4) | ((b ?? 0) >> 4)];
    out += b === undefined ? '=' : B64[((b & 15) << 2) | ((c ?? 0) >> 6)];
    out += c === undefined ? '=' : B64[c & 63];
  }
  return out;
}

export function base64Decode(text: string): number[] {
  const clean = text.replace(/-/g, '+').replace(/_/g, '/').replace(/[^A-Za-z0-9+/]/g, '');
  const out: number[] = [];
  for (let i = 0; i < clean.length; i += 4) {
    const v = [0, 1, 2, 3].map((k) => (i + k < clean.length ? B64.indexOf(clean[i + k]) : -1));
    out.push((v[0] << 2) | (v[1] >> 4));
    if (v[2] >= 0) out.push(((v[1] & 15) << 4) | (v[2] >> 2));
    if (v[3] >= 0) out.push(((v[2] & 3) << 6) | v[3]);
  }
  return out;
}

export const base64Url = (bytes: number[]): string => base64Encode(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

/** Gmail body data (base64url) → text; falls back to Latin-1 like the desktop app. */
export function decodeBody(data: string): string {
  const bytes = base64Decode(data);
  return decodeUtf8(bytes) ?? bytes.map((b) => String.fromCharCode(b)).join('');
}

// MARK: Gmail messages

type Json = Record<string, any>;

function findPart(part: Json, mime: string): string | null {
  if (part.mimeType === mime && typeof part.body?.data === 'string') return decodeBody(part.body.data);
  for (const p of (part.parts as Json[] | undefined) ?? []) {
    const t = findPart(p, mime);
    if (t !== null) return t;
  }
  return null;
}

export function extractBody(payload: Json): string {
  const plain = findPart(payload, 'text/plain');
  if (plain !== null) return plain;
  const html = findPart(payload, 'text/html');
  return html !== null ? stripHtml(html) : '';
}

/** A Gmail API message resource (`format=full` or `metadata`) → MailMessage. */
export function parseGmailMessage(m: Json): MailMessage {
  const payload = (m.payload as Json | undefined) ?? {};
  const headers: Record<string, string> = {};
  for (const h of (payload.headers as Json[] | undefined) ?? []) {
    if (typeof h.name === 'string' && typeof h.value === 'string') headers[h.name.toLowerCase()] = h.value;
  }
  const ms = Number(m.internalDate ?? 0);
  return {
    id: String(m.id ?? ''), threadId: String(m.threadId ?? ''), from: headers.from ?? '', to: headers.to ?? '', cc: headers.cc ?? '',
    subject: headers.subject ?? '(no subject)', date: new Date(Number.isFinite(ms) ? ms : 0).toISOString(),
    snippet: typeof m.snippet === 'string' ? m.snippet : '', body: payload.parts || payload.body ? extractBody(payload) : '',
    labelIds: Array.isArray(m.labelIds) ? (m.labelIds as string[]) : [],
    rfcMessageId: headers['message-id'] ?? '', references: headers.references ?? '',
  };
}

// MARK: Composing (RFC 5322 for the Gmail API)

/** RFC 2047 encoded word for non-ASCII header values. */
export function encodeHeader(s: string): string {
  return /[^\x00-\x7f]/.test(s) ? `=?UTF-8?B?${base64Encode(utf8Bytes(s))}?=` : s;
}

/** The message as base64url `raw`. */
export function buildRaw(o: { to: string; cc?: string[]; subject: string; body: string; inReplyTo?: string; references?: string }): string {
  const headers = [`To: ${o.to}`, `Subject: ${encodeHeader(o.subject)}`, 'MIME-Version: 1.0', 'Content-Type: text/plain; charset=UTF-8', 'Content-Transfer-Encoding: base64'];
  if (o.cc && o.cc.length) headers.splice(1, 0, `Cc: ${o.cc.join(', ')}`);
  if (o.inReplyTo) {
    headers.push(`In-Reply-To: ${o.inReplyTo}`);
    headers.push(`References: ${[o.references ?? '', o.inReplyTo].filter(Boolean).join(' ')}`);
  }
  const b64 = base64Encode(utf8Bytes(o.body)).replace(/(.{76})/g, '$1\r\n');
  return base64Url(utf8Bytes(`${headers.join('\r\n')}\r\n\r\n${b64}`));
}

// MARK: Items for the page

export interface InboxItem {
  id: string;
  threadId: string;
  subject: string;
  from: string;
  /** ISO 8601 */
  date: string;
  kind: SenderKind;
  important: boolean;
  answered: boolean;
  hasDraft: boolean;
  status: string;
  /** From the AI triage; empty when it did not run. */
  topic: string;
  needsReply: boolean;
}
