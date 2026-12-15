import { AppError, HttpError } from '../platform';
import { googleId } from '../core/config';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';
import { SalesforceClient } from '../services/salesforce';
import { fieldNames, loadProgram } from '../services/salesforceProgram';
import { Gmail } from '../services/gmail';
import { KnowledgeBase, appendix, documentId, learningPrompt, parseFacts } from '../services/knowledgeBase';
import { extractJson } from '../services/ai';
import {
  DEFAULT_ASSISTANT, addressOf, answeredByThread, buildRaw, classifyByRules, composeDraftBody, defaultGreeting, domainOf, draftStatus,
  ensureSignOff, identify, parseDraft, parseTriage, redact, replyCC, replyPrompt, replySubject, signOffFullName, signOffName, triagePrompt, wantsDraft,
} from '../core/inboxTriage';
import type { HostInfo, InboxItem, MailMessage, MailTriage, SenderIdentity, SenderMatch, TourContext } from '../core/inboxTriage';
import {
  applyExtraction, classify, collect, domainsFromWebsite, extractionPrompt, isPrivateAddress, leadFields, mailQuery, normalizeName, signatureExcerpt, splitName,
  FREEMAIL_DOMAINS,
} from '../core/mailContacts';
import type { Candidate, ExistingRecord, ScanResult, TourInfo, Visit } from '../core/mailContacts';

/**
 * The email assistant (scan, triage, draft replies) and "Contacts from emails". Replies are only ever created as Gmail
 * drafts for the user to review and send. Salesforce is written only after the page sent an explicit `confirm`.
 * The scan runs in small chunks with a resumable cursor (6-minute limit); the page calls again until `remaining` is 0.
 */

type Json = Record<string, any>;

export const MAX_SCAN_TOTAL = 50;
const PAGE_SIZE = 25;
const MAX_PER_CALL = 6;
/** Time the page-initiated scan may use per call (the Apps Script limit is 360 s; AI calls take long). */
const CALL_BUDGET_MS = 150_000;
const HANDLED_CAP = 300;

export const PROP_INBOX = { handled: 'inbox.handled', program: 'inbox.program', cursor: 'inbox.cursor', running: 'inbox.running' } as const;

const esc = (s: string): string => SalesforceClient.esc(s);

// MARK: Salesforce lookups

function contactFieldList(sf: SalesforceClient): string {
  const available = fieldNames(sf, 'Contact');
  return ['Id', 'Name', 'Email', 'AccountId', 'Account.Name', ...[sf.mapping.get('contact.greeting'), sf.mapping.get('contact.vip')].filter((f) => available.has(f))].join(', ');
}

/** Contacts, leads (converted ones too: the address is taken) and active users for many addresses, by lower-case address. */
export function peopleByEmail(sf: SalesforceClient, emails: string[]): Record<string, (SenderMatch & ExistingRecord)[]> {
  const out: Record<string, (SenderMatch & ExistingRecord)[]> = {};
  const all = [...new Set(emails.map((e) => e.toLowerCase()))].sort();
  if (all.length === 0) return out;
  const fields = contactFieldList(sf);
  const greeting = sf.mapping.get('contact.greeting');
  for (let i = 0; i < all.length; i += 80) {
    const list = all.slice(i, i + 80).map((e) => `'${esc(e)}'`).join(',');
    const add = (rows: Json[], kind: 'contact' | 'lead' | 'user'): void => {
      for (const r of rows) {
        const email = String(r.Email ?? '').toLowerCase();
        (out[email] ??= []).push({
          kind, id: String(r.Id), name: String(r.Name ?? ''), email,
          accountId: kind === 'contact' ? (r.AccountId ?? undefined) : undefined,
          accountName: kind === 'contact' ? (r.Account?.Name ?? undefined) : kind === 'lead' ? (r.Company ?? undefined) : undefined,
          greeting: kind === 'contact' && typeof r[greeting] === 'string' ? r[greeting] : undefined,
        });
      }
    };
    add(sf.query(`SELECT ${fields} FROM Contact WHERE Email IN (${list})`), 'contact');
    add(sf.query(`SELECT Id, Name, Email, Company FROM Lead WHERE Email IN (${list})`), 'lead');
    add(sf.query(`SELECT Id, Name, Email FROM User WHERE Email IN (${list}) AND IsActive = true`), 'user');
  }
  return out;
}

/** The tour's host visits with the mail domains of their organisations and the contacts already on each visit. */
export function mailScanVisits(sf: SalesforceClient, programId: string): { visits: Visit[]; emails: string[] } {
  const m = sf.mapping;
  const available = fieldNames(sf, 'Opportunity');
  const recipient = m.get('hostVisit.recipient');
  const rel = m.get('hostVisit.recipientRelationship');
  const start = m.get('hostVisit.visitStart');
  const hasRecipient = available.has(recipient);
  const select = ['Id', 'Name', 'StageName', 'AccountId', 'Account.Name', 'Account.Website', ...(hasRecipient ? [recipient, `${rel}.Email`] : [])];
  const rows = sf.query(`SELECT ${select.join(', ')} FROM Opportunity WHERE CampaignId = '${esc(programId)}' ORDER BY ${available.has(start) ? `${start} NULLS LAST, ` : ''}Name`);
  const emails: string[] = [];
  const doms = new Map<string, Set<string>>();
  const visits: Visit[] = rows.map((r) => {
    const set = new Set<string>(domainsFromWebsite(String(r.Account?.Website ?? '')));
    const ids: string[] = [];
    if (hasRecipient) {
      if (typeof r[recipient] === 'string') ids.push(r[recipient]);
      const e = r[rel]?.Email;
      if (typeof e === 'string') { set.add(domainOf(e)); emails.push(e.toLowerCase()); }
    }
    doms.set(String(r.Id), set);
    return {
      id: String(r.Id), name: String(r.Name ?? ''), organization: String(r.Account?.Name ?? ''), accountId: r.AccountId ?? undefined,
      declined: r.StageName === m.get('hostVisit.stageDeclined'), domains: [], contactIds: ids,
    };
  });
  if (visits.length) {
    const opps = visits.map((v) => `'${esc(v.id)}'`).join(',');
    for (const r of sf.query(`SELECT OpportunityId, ContactId, Contact.Email FROM OpportunityContactRole WHERE OpportunityId IN (${opps})`)) {
      const v = visits.find((x) => x.id === r.OpportunityId);
      if (!v) continue;
      if (typeof r.ContactId === 'string' && !v.contactIds.includes(r.ContactId)) v.contactIds.push(r.ContactId);
      const e = r.Contact?.Email;
      if (typeof e === 'string') { doms.get(v.id)!.add(domainOf(e)); emails.push(e.toLowerCase()); }
    }
    const accounts = [...new Set(visits.map((v) => v.accountId).filter((x): x is string => !!x))].sort();
    if (accounts.length) {
      const list = accounts.map((a) => `'${esc(a)}'`).join(',');
      for (const r of sf.query(`SELECT AccountId, Email FROM Contact WHERE AccountId IN (${list}) AND Email != null LIMIT 2000`)) {
        const e = String(r.Email ?? '').toLowerCase();
        if (!e) continue;
        emails.push(e);
        for (const v of visits) if (v.accountId === r.AccountId) doms.get(v.id)!.add(domainOf(e));
      }
    }
  }
  for (const v of visits) v.domains = [...doms.get(v.id)!].filter((d) => d !== '' && !FREEMAIL_DOMAINS.has(d)).sort();
  return { visits, emails };
}

// MARK: Scan context

/** Everything one scan run needs; built once per call (or once per trigger run). */
export interface ScanCtx {
  ctx: Ctx;
  gmail: Gmail;
  tour: TourContext;
  hosts: HostInfo;
  handled: Set<string>;
  draftThreads: Set<string>;
  own: string;
  warnings: string[];
  programKnowledgeBase: string;
  knowledge(): string;
  userName(): string;
}

export function loadHandled(ctx: Ctx): Set<string> {
  try {
    const v = JSON.parse(ctx.platform.userProps.get(PROP_INBOX.handled) ?? '[]');
    return new Set(Array.isArray(v) ? v.filter((x): x is string => typeof x === 'string') : []);
  } catch { return new Set(); }
}

/** Only message ids (no contents), newest kept, capped so the property stays small. */
export function saveHandled(ctx: Ctx, handled: Set<string>): void {
  const ids = [...handled].slice(-HANDLED_CAP);
  ctx.platform.userProps.set(PROP_INBOX.handled, JSON.stringify(ids));
}

export function buildScanCtx(ctx: Ctx, programId: string): ScanCtx {
  const gmail = new Gmail(ctx.platform);
  const warnings: string[] = [];
  let tour: TourContext = { name: 'Fulbright study tour', city: '', start: '', end: '' };
  let programKb = '';
  const hosts: HostInfo = { emails: new Set(), domains: new Set() };
  if (ctx.sf.isConnected && programId) {
    try {
      const p = loadProgram(ctx.sf, programId);
      tour = { name: p.name, city: p.city ?? '', start: p.start, end: p.end };
      programKb = p.knowledgeBase ?? '';
      const v = mailScanVisits(ctx.sf, programId);
      for (const x of v.visits) for (const d of x.domains) hosts.domains.add(d);
      for (const e of v.emails) hosts.emails.add(e);
    } catch (e) {
      warnings.push(e instanceof AppError || e instanceof HttpError ? `Program data could not be read: ${e.message}` : 'Program data could not be read.');
    }
  } else if (!ctx.sf.isConnected) warnings.push('Salesforce is not connected: senders are not recognised and officials are not highlighted.');
  let kb: string | undefined;
  let user: string | undefined;
  return {
    ctx, gmail, tour, hosts, handled: loadHandled(ctx), draftThreads: new Set(), own: '', warnings, programKnowledgeBase: programKb,
    knowledge() {
      if (kb !== undefined) return kb;
      kb = '';
      const id = documentId(programKb) ?? documentId(googleId(ctx.config.knowledgeBaseURL));
      if (id) {
        try { kb = new KnowledgeBase(ctx.platform).text(id); } catch { warnings.push('The knowledge base could not be read; replies use the tour data only.'); }
      }
      return kb;
    },
    userName() {
      if (user !== undefined) return user;
      user = '';
      if (ctx.sf.isConnected && ctx.userEmail) {
        try { user = String(ctx.sf.query(`SELECT Name FROM User WHERE Email = '${esc(ctx.userEmail.toLowerCase())}' AND IsActive = true LIMIT 1`)[0]?.Name ?? ''); } catch { /* sign off with the team name */ }
      }
      return user;
    },
  };
}

function lookupIdentities(sc: ScanCtx, messages: MailMessage[]): Map<string, SenderIdentity> {
  const out = new Map<string, SenderIdentity>();
  let people: Record<string, SenderMatch[]> = {};
  if (sc.ctx.sf.isConnected) {
    try { people = peopleByEmail(sc.ctx.sf, messages.map((m) => addressOf(m.from))); } catch { sc.warnings.push('Senders could not be looked up in Salesforce.'); }
  }
  for (const m of messages) {
    const a = addressOf(m.from);
    out.set(m.id, identify(a, people[a] ?? [], sc.hosts));
  }
  return out;
}

// MARK: Drafting

export interface CreatedDraft { draftId: string; messageId: string; gmailUrl: string; subject: string; body: string; confident: boolean; missingInfo: string[]; status: string }

/** Asks the AI for a reply and stores it as a Gmail draft in the mail's thread. Never sends. */
export function createReplyDraft(sc: ScanCtx, m: MailMessage, identity: SenderIdentity): CreatedDraft {
  const ctx = sc.ctx;
  if (!ctx.ai.isConfigured) throw new AppError(`No ${ctx.ai.name} API key is set up for you (Settings → My API keys).`);
  const first = signOffName(sc.userName());
  const full = signOffFullName(sc.userName());
  const p = replyPrompt(m, {
    sender: identity.kind, greeting: identity.record?.greeting, signOffName: first, signOffFullName: full, tour: sc.tour,
    knowledgeBase: sc.knowledge(), settings: DEFAULT_ASSISTANT,
  });
  const d = parseDraft(extractJson(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true })));
  if (!d) throw new AppError('The AI answer could not be read. Try again.');
  const body = identity.kind === 'Official' ? ensureSignOff(d.body, full, [first]) : ensureSignOff(d.body, first);
  if (!sc.own) sc.own = sc.gmail.myAddress();
  const raw = buildRaw({
    to: addressOf(m.from), cc: replyCC(m, sc.own), subject: replySubject(m.subject),
    body: composeDraftBody(body, sc.gmail.signature(), m), inReplyTo: m.rfcMessageId, references: m.references,
  });
  const ref = sc.gmail.createDraft(raw, m.threadId);
  sc.draftThreads.add(m.threadId);
  return {
    draftId: ref.id, messageId: ref.messageId, gmailUrl: Gmail.draftUrl(ref.messageId), subject: replySubject(m.subject), body,
    confident: d.confident, missingInfo: d.missingInfo ?? [], status: draftStatus(d),
  };
}

// MARK: Scan

export interface ScanOutcome { items: InboxItem[]; scanned: number; remaining: number; cursor: string; warnings: string[] }

interface Cursor { t: string; o: number; n: number }

function parseCursor(s: string): Cursor {
  try {
    const c = JSON.parse(s) as Cursor;
    if (typeof c.t === 'string' && Number.isInteger(c.o) && Number.isInteger(c.n) && c.o >= 0 && c.n >= 0) return c;
  } catch { /* start from the beginning */ }
  return { t: '', o: 0, n: 0 };
}

/** One message: rules first, AI triage only where the rules do not exclude it, a draft only where a reply is needed. */
function processMessage(sc: ScanCtx, m: MailMessage, identity: SenderIdentity): InboxItem {
  const { ctx, gmail } = sc;
  const rules = classifyByRules(m, identity, DEFAULT_ASSISTANT.urgentKeywords);
  const answeredId = gmail.labelId(ctx.config.answeredLabel);
  let answered = m.labelIds.includes(answeredId);
  if (!answered && identity.kind !== 'Team' && !rules.automated) {
    try {
      if (answeredByThread(gmail.threadSummary(m.threadId), m.id)) {
        answered = true;
        gmail.addLabels(m.id, [ctx.config.answeredLabel]);
      }
    } catch { /* not decisive */ }
  }
  let hasDraft = sc.draftThreads.has(m.threadId);
  let triage: MailTriage | undefined;
  let status = identity.kind === 'Team' ? 'Team' : answered ? 'Answered' : hasDraft ? 'Draft in Gmail' : 'Checked';
  let aiDone = false;
  const aiOn = ctx.ai.isConfigured;

  if (!rules.skipAi && !answered && !sc.handled.has(m.id) && aiOn) {
    try {
      const p = triagePrompt(m, identity, sc.tour);
      triage = parseTriage(extractJson(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true })));
      aiDone = triage !== undefined;
    } catch (e) { status = e instanceof AppError ? e.message : 'The AI could not be reached.'; }
  }

  const important = rules.important || triage?.importance === 'high';
  if (important && !m.labelIds.includes(gmail.labelId(ctx.config.importantLabel))) {
    try { gmail.addLabels(m.id, [ctx.config.importantLabel], !m.labelIds.includes('STARRED')); } catch { /* shown as important anyway */ }
  }

  if (triage && wantsDraft(identity, triage, answered, hasDraft)) {
    try {
      status = createReplyDraft(sc, m, identity).status;
      hasDraft = true;
    } catch (e) { aiDone = false; status = e instanceof AppError ? e.message : 'The draft could not be created.'; }
  } else if (triage) {
    status = hasDraft ? 'Draft in Gmail' : triage.needsReply ? 'Needs a reply' : 'No reply needed';
  }
  if (aiDone) sc.handled.add(m.id);
  return {
    id: m.id, threadId: m.threadId, subject: m.subject, from: m.from, date: m.date, kind: identity.kind, important, answered, hasDraft, status,
    topic: triage?.topic ?? '', needsReply: triage?.needsReply ?? false,
  };
}

/** Scans one chunk of the inbox (newest first). Resumable: pass the returned cursor to continue; remaining 0 = done. */
export function scanChunk(sc: ScanCtx, cursor: string, opts: { maxMessages?: number; deadline: number }): ScanOutcome {
  const { gmail, ctx } = sc;
  const cur = parseCursor(cursor);
  if (!sc.own) sc.own = gmail.myAddress();
  const page = gmail.list(ctx.config.inboxQuery, PAGE_SIZE, cur.t);
  const ids = page.ids.slice(cur.o, cur.o + Math.min(opts.maxMessages ?? MAX_PER_CALL, MAX_SCAN_TOTAL - cur.n));
  if (cur.o === 0) {
    try { for (const d of gmail.listDrafts()) sc.draftThreads.add(d.threadId); } catch { /* drafts unknown: no duplicate check */ }
  }
  const messages: MailMessage[] = [];
  let attempted = 0;
  for (const id of ids) {
    if (messages.length > 0 && ctx.platform.now().getTime() > opts.deadline) break;
    attempted++;
    try { messages.push(gmail.get(id)); } catch (e) { if (!(e instanceof HttpError && e.status === 404)) throw e; }
  }
  const identities = lookupIdentities(sc, messages);
  const items: InboxItem[] = [];
  // messages that were not fetched or not processed in time stay for the next call
  let consumed = attempted;
  for (const m of messages) {
    if (items.length > 0 && ctx.platform.now().getTime() > opts.deadline) { consumed = ids.indexOf(m.id); break; }
    items.push(processMessage(sc, m, identities.get(m.id)!));
  }
  const o = cur.o + consumed;
  const n = cur.n + consumed;
  saveHandled(ctx, sc.handled);
  let next: Cursor | null;
  if (n >= MAX_SCAN_TOTAL) next = null;
  else if (o < page.ids.length) next = { t: cur.t, o, n };
  else if (page.nextPageToken) next = { t: page.nextPageToken, o: 0, n };
  else next = null;
  const left = next ? Math.max(1, Math.min(MAX_SCAN_TOTAL - n, page.ids.length - o + (page.nextPageToken ? PAGE_SIZE : 0))) : 0;
  ctx.platform.log(`scanInbox chunk: ${items.length} messages, ${left} remaining`);
  return { items, scanned: consumed, remaining: left, cursor: next ? JSON.stringify(next) : '', warnings: [...new Set(sc.warnings)] };
}

const byImportance = (a: InboxItem, b: InboxItem): number =>
  (a.important === b.important ? 0 : a.important ? -1 : 1) || (a.date < b.date ? 1 : a.date > b.date ? -1 : 0);

// MARK: Contacts from emails

const MAX_HEADERS = 300;
const MAX_SIGNATURES = 40;

function tourInfoOf(p: { name: string; city: string; start: string; end: string }): TourInfo {
  return { name: p.name, campaignName: p.name, city: p.city, start: p.start, end: p.end };
}

function contactsFromEmails(ctx: Ctx, programId: string): ScanResult & { truncated: boolean; aiRead: number } {
  const sf = ctx.sf;
  const program = loadProgram(sf, programId);
  const tour = tourInfoOf({ name: program.name, city: program.city ?? '', start: program.start, end: program.end });
  const { visits } = mailScanVisits(sf, programId);
  const query = mailQuery(tour, visits);
  const gmail = new Gmail(ctx.platform);
  const own = gmail.myAddress();
  const ids = gmail.listAll(query, MAX_HEADERS + 1);
  const truncated = ids.length > MAX_HEADERS;
  const messages = ids.slice(0, MAX_HEADERS).map((id) => gmail.getHeaders(id));

  const skip = [...ctx.config.calendarGuests.map((g) => g.toLowerCase()), ...(own ? [own] : [])];
  const skipDomains: string[] = [];
  if (own && !FREEMAIL_DOMAINS.has(domainOf(own))) skipDomains.push(domainOf(own));
  const sightings = collect(messages, skip, skipDomains);
  const people = peopleByEmail(sf, sightings.map((s) => s.address));
  const leadIds = Object.values(people).flat().filter((r) => r.kind === 'lead').map((r) => r.id);
  const result = classify(sightings, people, visits, { skipLeadIds: leadIds.length ? participantOrConvertedLeadIds(sf, leadIds) : [], query, scannedMails: messages.length });

  let aiRead = 0;
  if (ctx.ai.isConfigured && result.newPeople.length) {
    const rows = result.newPeople.slice(0, MAX_SIGNATURES);
    const excerpts: Record<string, string> = {};
    for (const c of rows) {
      if (!c.sentMessageId) continue;
      try { excerpts[c.address] = redact(signatureExcerpt(gmail.get(c.sentMessageId).body)); } catch { /* no signature for this one */ }
    }
    for (let i = 0; i < rows.length; i += 20) {
      const chunk = rows.slice(i, i + 20);
      const p = extractionPrompt(chunk, excerpts, tour);
      try { aiRead += applyExtraction(extractJson(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true })), chunk); } catch { /* keep the header data */ }
    }
  }
  ctx.platform.log(`contactsFromEmails: ${messages.length} mails, ${result.newPeople.length} new, ${result.unlinked.length} unlinked`);
  return { ...result, truncated, aiRead };
}

/** Of these leads, the ones never to relate to a host visit: members of any campaign and leads that were converted. */
export function participantOrConvertedLeadIds(sf: SalesforceClient, leadIds: string[]): string[] {
  const out = new Set<string>();
  const ids = [...new Set(leadIds)].sort();
  for (let i = 0; i < ids.length; i += 150) {
    const list = ids.slice(i, i + 150).map((x) => `'${esc(x)}'`).join(',');
    for (const r of sf.query(`SELECT LeadId FROM CampaignMember WHERE LeadId IN (${list})`)) if (typeof r.LeadId === 'string') out.add(r.LeadId);
    for (const r of sf.query(`SELECT Id FROM Lead WHERE Id IN (${list}) AND IsConverted = true`)) out.add(String(r.Id));
  }
  return [...out];
}

function creatableFields(sf: SalesforceClient, object: string): Set<string> {
  const d = sf.call('GET', `/sobjects/${object}/describe`) as { fields: { name: string; createable: boolean }[] };
  return new Set(d.fields.filter((f) => f.createable).map((f) => f.name));
}

function addRole(sf: SalesforceClient, opportunityId: string, contactId: string): void {
  const n = sf.count(`SELECT COUNT() FROM OpportunityContactRole WHERE OpportunityId = '${esc(opportunityId)}' AND ContactId = '${esc(contactId)}'`);
  if (n === 0) sf.call('POST', '/sobjects/OpportunityContactRole', { OpportunityId: opportunityId, ContactId: contactId });
}

export interface AddContactResult { action: 'lead_created' | 'contact_created' | 'linked'; id: string; message: string }

function addContactFromEmail(ctx: Ctx, args: Json): AddContactResult {
  if (args.confirm !== true) throw new AppError('Please confirm before anything is written to Salesforce.');
  const sf = ctx.sf;
  const programId = need(args, 'programId');
  const email = need(args, 'email').trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[a-z]{2,}$/i.test(email)) throw new AppError('That is not a valid email address.');
  const str = (k: string): string => (typeof args[k] === 'string' ? (args[k] as string).trim() : '');
  const visitId = str('visitId');
  const accountId = str('accountId');
  let first = str('firstName');
  let last = str('lastName');
  if (!last) {
    const n = splitName(str('name'), email);
    first = first || n.first; last = n.last;
  }
  const existing = peopleByEmail(sf, [email])[email] ?? [];
  if (existing.some((r) => r.kind === 'user')) throw new AppError('This is a colleague with a Salesforce login; nothing to add.');
  const contact = existing.find((r) => r.kind === 'contact');
  if (contact) {
    if (!visitId) throw new AppError(`${contact.name} already exists as contact. Choose a host visit to link the contact to it.`);
    addRole(sf, visitId, contact.id);
    return { action: 'linked', id: contact.id, message: `${contact.name} linked to the host visit.` };
  }
  if (existing.length) throw new AppError(`${existing[0].name} already exists as ${existing[0].kind}: nothing created. Convert members and leads in Salesforce.`);
  if (!last) throw new AppError(`Enter the last name of ${email} first.`);

  if (accountId) {
    const fields: Json = { FirstName: first.slice(0, 40), LastName: last.slice(0, 80), Email: email, AccountId: accountId };
    if (str('title')) fields.Title = str('title').slice(0, 128);
    const g = sf.mapping.get('contact.greeting');
    if (fieldNames(sf, 'Contact').has(g)) fields[g] = defaultGreeting(undefined, first).slice(0, 100);
    const r = sf.call('POST', '/sobjects/Contact', fields) as Json;
    const id = String(r.id ?? '');
    if (visitId) addRole(sf, visitId, id);
    return { action: 'contact_created', id, message: `${first} ${last} added as contact${visitId ? ' of the host visit' : ''}.` };
  }

  const org = str('organization');
  if (!org) throw new AppError(`Enter the company of ${email} first.`);
  const program = loadProgram(sf, programId);
  const cand: Candidate = {
    address: email, displayName: str('name'), mails: Number(args.mails) > 0 ? Number(args.mails) : 1, lastDate: '', lastSubject: str('lastSubject'),
    firstName: normalizeName(first), lastName: normalizeName(last), title: str('title'), organization: org, reason: '', selected: true,
    hostVisit: str('hostVisit'), isFunctionAddress: false,
  };
  if (isPrivateAddress(email) && cand.hostVisit) cand.hostVisit = '';
  const fields = leadFields(cand, {
    tourName: program.name, greetingField: sf.mapping.get('member.greeting'),
    leadSource: { field: sf.mapping.get('member.leadSource'), value: sf.mapping.get('member.leadSourceValue') },
    allowed: creatableFields(sf, 'Lead'),
  });
  const r = sf.call('POST', '/sobjects/Lead', fields) as Json;
  return { action: 'lead_created', id: String(r.id ?? ''), message: `${first} ${last} added as lead. Convert it to a contact in Salesforce.` };
}

// MARK: Handlers

export const inboxApi: HandlerMap = {
  /** Scans one chunk of the inbox. The page calls again with the returned cursor until `remaining` is 0. */
  scanInbox: (ctx, args) => {
    const programId = need(args, 'programId');
    ctx.platform.userProps.set(PROP_INBOX.program, programId);
    const sc = buildScanCtx(ctx, programId);
    const cursor = typeof args.cursor === 'string' ? args.cursor : '';
    const out = scanChunk(sc, cursor, { deadline: ctx.platform.now().getTime() + CALL_BUDGET_MS });
    out.items.sort(byImportance);
    return out;
  },

  /** Drafts a reply for one mail as a Gmail draft (never sent). */
  draftReply: (ctx, args) => {
    const programId = need(args, 'programId');
    const messageId = need(args, 'messageId');
    const sc = buildScanCtx(ctx, programId);
    const m = sc.gmail.get(messageId);
    if (!args.force) {
      try { if (sc.gmail.listDrafts().some((d) => d.threadId === m.threadId)) throw new AppError('There is already a draft in this thread. Open it in Gmail, or ask again with "force" to create another one.'); }
      catch (e) { if (e instanceof AppError) throw e; }
    }
    const identity = lookupIdentities(sc, [m]).get(m.id)!;
    return createReplyDraft(sc, m, identity);
  },

  contactsFromEmails: (ctx, args) => contactsFromEmails(ctx, need(args, 'programId')),

  addContactFromEmail: (ctx, args) => addContactFromEmail(ctx, args),

  /** Facts the team's approved reply adds to the knowledge base (nothing is written). */
  proposeKnowledgeFacts: (ctx, args) => {
    const sc = buildScanCtx(ctx, need(args, 'programId'));
    const p = learningPrompt(need(args, 'question'), need(args, 'answer'), sc.knowledge());
    return { facts: parseFacts(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true })) };
  },

  /** Appends reviewed facts to the knowledge base document; only with `confirm: true`. */
  addKnowledgeFacts: (ctx, args) => {
    if (args.confirm !== true) throw new AppError('Please confirm before the knowledge base is changed.');
    const facts = (need<unknown[]>(args, 'facts', 'array')).filter((f): f is string => typeof f === 'string' && f.trim() !== '');
    if (facts.length === 0) throw new AppError('No facts to add.');
    const sc = buildScanCtx(ctx, need(args, 'programId'));
    const id = documentId(sc.programKnowledgeBase) ?? documentId(googleId(ctx.config.knowledgeBaseURL));
    if (!id) throw new AppError('No knowledge base document is linked to this program or set in the configuration.');
    const safe = parseFacts(JSON.stringify({ newFacts: facts }));
    if (safe.length === 0) throw new AppError('The facts contain personal data (emails or numbers) and were not added.');
    new KnowledgeBase(ctx.platform).append(id, appendix(safe, ctx.platform.now().toISOString().slice(0, 10)));
    return { added: safe.length };
  },
};
