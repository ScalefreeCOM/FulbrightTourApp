/**
 * "Contacts from emails" (wrap-up): finds the people the team exchanged mails with about a tour and checks which of
 * them are missing in Salesforce, or exist but are not yet linked to any host visit. Port of MailContacts.swift.
 * Pure logic: the handlers fetch mail headers and Salesforce records, this decides what to show.
 */
import { addressOf, defaultGreeting, displayNameOf, domainOf, isAutomated, isValidEmail, splitHeader, stripQuoted } from './inboxTriage';
import type { MailMessage } from './inboxTriage';

export const FREEMAIL_DOMAINS = new Set(['gmail.com', 'googlemail.com', 'gmx.de', 'gmx.net', 'web.de', 'outlook.com', 'outlook.de', 'hotmail.com', 'hotmail.de',
  'yahoo.com', 'yahoo.de', 'icloud.com', 'me.com', 't-online.de', 'posteo.de', 'proton.me', 'protonmail.com']);

/** Mail services, calendars and tools: never people to add. */
const SERVICE_DOMAINS = ['google.com', 'calendar.google.com', 'docs.google.com', 'salesforce.com', 'pandadoc.com', 'pandadoc.net',
  'docusign.net', 'zoom.us', 'mailchimp.com', 'mcsv.net', 'sendgrid.net', 'amazonses.com'];

export interface Visit {
  id: string;
  name: string;
  organization: string;
  accountId?: string;
  declined: boolean;
  /** Mail domains of the organisation: website and the addresses of its contacts. */
  domains: string[];
  /** Contacts already on the visit (contact roles and the attendee-list recipient). */
  contactIds: string[];
}

export const visitLabel = (v: Visit): string => (v.organization === '' ? v.name : v.organization);

export interface Sighting {
  address: string;
  displayName: string;
  mails: number;
  /** ISO 8601 */
  lastDate: string;
  lastSubject: string;
  /** The newest mail this person sent (its signature tells name, organisation and job title). */
  sentMessageId?: string;
  sentDate?: string;
}

export interface ExistingRecord { kind: 'contact' | 'lead' | 'user'; id: string; name: string; email: string; accountId?: string; accountName?: string }

export interface Candidate {
  address: string;
  displayName: string;
  mails: number;
  lastDate: string;
  lastSubject: string;
  existing?: ExistingRecord;
  firstName: string;
  lastName: string;
  title: string;
  organization: string;
  /** Host visit to relate the contact to. */
  visitId?: string;
  reason: string;
  selected: boolean;
  sentMessageId?: string;
  /** Host visit whose organisation matches (a hint). */
  hostVisit: string;
  /** Set by the AI: the address belongs to a function or office, not a person. */
  isFunctionAddress: boolean;
}

export interface ScanResult {
  query: string;
  scannedMails: number;
  newPeople: Candidate[];
  unlinked: Candidate[];
  visits: Visit[];
}

export const visitsWithoutContacts = (r: ScanResult): Visit[] => r.visits.filter((v) => v.contactIds.length === 0 && !v.declined);

export const domain = domainOf;
export const isPrivateAddress = (address: string): boolean => FREEMAIL_DOMAINS.has(domainOf(address));

/** Last name and company present, a person's work address: ticked for "Add selected". */
export const isReadyAsLead = (c: Candidate): boolean =>
  c.lastName.trim() !== '' && c.organization.trim() !== '' && !isPrivateAddress(c.address) && !c.isFunctionAddress;

// MARK: Names

const PARTICLES = new Set(['von', 'van', 'de', 'der', 'den', 'du', 'da', 'di', 'la', 'le', 'zu', 'zum', 'zur', 'del', 'dos', 'das', 'ter']);

function clean(s: string): string {
  return s.replace(/[​-‏‪-‮⁠﻿]/g, '').replace(/ /g, ' ').split(/\s+/).filter(Boolean).join(' ');
}

const cap = (s: string): string => (s === '' ? s : s[0].toUpperCase() + s.slice(1).toLowerCase());

/** Fixes ALL-CAPS / all-lower names; leaves deliberately mixed case (McDonald, DeLuca) untouched. */
export function normalizeName(s: string): string {
  const v = clean(s);
  const letters = [...v].filter((c) => c.toLowerCase() !== c.toUpperCase()).join('');
  if (letters === '') return v;
  const allUpper = letters === letters.toUpperCase();
  const allLower = letters === letters.toLowerCase();
  if (!allUpper && !allLower) return v;
  return v.split(' ').map((w, i) => {
    if (i > 0 && PARTICLES.has(w.toLowerCase())) return w.toLowerCase();
    return w.split('-').map((part) => part.split("'").map(cap).join("'")).join('-');
  }).join(' ');
}

/** First and last name from the display name ("Jane Doe", "Doe, Jane", "DOE Jane") or else the address ("jane.doe@"). */
export function splitName(displayName: string, address: string): { first: string; last: string } {
  let n = displayName.replace(/^[ "']+|[ "']+$/g, '');
  const paren = n.indexOf('(');
  if (paren >= 0) n = n.slice(0, paren).trim();
  if (n === '' || n.includes('@')) {
    const local = address.split('@')[0] ?? '';
    const bits = local.split(/[.\-_]/).filter((b) => b.length > 1 && !/\d/.test(b));
    if (bits.length < 2) return { first: '', last: '' }; // "info@", "jdoe@": the user types the name
    return { first: normalizeName(bits.slice(0, -1).join(' ')), last: normalizeName(bits[bits.length - 1]) };
  }
  if (n.includes(',')) {
    const i = n.indexOf(',');
    return { first: normalizeName(n.slice(i + 1).trim()), last: normalizeName(n.slice(0, i).trim()) };
  }
  const words = n.split(' ').filter(Boolean);
  if (words.length <= 1) return { first: '', last: normalizeName(n) };
  const isCaps = (w: string) => w === w.toUpperCase();
  // "DOE Jane": the surname in capitals comes first (common in EU institutions)
  if (words[0].length > 1 && isCaps(words[0]) && /[A-Za-z]/.test(words[0]) && words.slice(1).some((w) => !isCaps(w))) {
    let k = 0;
    while (k < words.length && isCaps(words[k])) k++;
    return { first: normalizeName(words.slice(k).join(' ')), last: normalizeName(words.slice(0, k).join(' ')) };
  }
  return { first: normalizeName(words.slice(0, -1).join(' ')), last: normalizeName(words[words.length - 1]) };
}

/** Organisation name to start with when no host visit matches: "example-court.lu" → "Example-court". */
export function organizationGuess(d: string): string {
  if (d === '' || FREEMAIL_DOMAINS.has(d)) return '';
  const parts = d.split('.');
  const name = parts.length >= 2 ? parts[parts.length - 2] : d;
  return name.slice(0, 1).toUpperCase() + name.slice(1);
}

// MARK: Websites and domains

/** "https://www.curia.example.eu/jcms" → "curia.example.eu". */
export function domainFromWebsite(site: string): string | null {
  let s = site.toLowerCase().trim();
  if (!s) return null;
  const i = s.indexOf('://');
  if (i >= 0) s = s.slice(i + 3);
  s = (s.split('/')[0] ?? '').split(':')[0] ?? '';
  if (s.startsWith('www.')) s = s.slice(4);
  return s.includes('.') ? s : null;
}

/** Mail domains for an organisation's website: the host, plus its parent when that is still specific. */
export function domainsFromWebsite(site: string): string[] {
  const d = domainFromWebsite(site);
  if (!d) return [];
  const labels = d.split('.');
  return labels.length >= 4 ? [d, labels.slice(1).join('.')] : [d];
}

/** Domains for the search: no private mail services, no sub-domain whose parent is in the list, sorted. */
export function searchDomains(domains: string[]): string[] {
  const all = [...new Set(domains.map((d) => d.toLowerCase()).filter((d) => d !== '' && !FREEMAIL_DOMAINS.has(d)))];
  return all.filter((d) => !all.some((o) => d.endsWith(`.${o}`))).sort();
}

// MARK: Gmail query

export interface TourInfo { name: string; campaignName?: string; city: string; start: string; end: string }

function dayParts(day: string): Date {
  const m = day.match(/^(\d{4})-(\d{2})-(\d{2})/);
  return m ? new Date(Date.UTC(+m[1], +m[2] - 1, +m[3])) : new Date(0);
}

function gmailDay(d: Date): string {
  const p = (n: number) => (n < 10 ? `0${n}` : String(n));
  return `${d.getUTCFullYear()}/${p(d.getUTCMonth() + 1)}/${p(d.getUTCDate())}`;
}

/** Mails about the tour: with the host organisations' domains, or naming the city or the program, from ten months before until three months after. */
export function mailQuery(tour: TourInfo, visits: Visit[]): string {
  const after = dayParts(tour.start); after.setUTCMonth(after.getUTCMonth() - 10);
  const before = dayParts(tour.end); before.setUTCMonth(before.getUTCMonth() + 3);
  const terms: string[] = [...searchDomains(visits.flatMap((v) => v.domains))];
  for (const phrase of [tour.city, tour.campaignName ? tour.campaignName : tour.name]) {
    const p = phrase.replace(/"/g, '').trim();
    if (p && !terms.includes(`"${p}"`)) terms.push(`"${p}"`);
  }
  const any = terms.length ? ` {${terms.join(' ')}}` : '';
  return `after:${gmailDay(after)} before:${gmailDay(before)}${any} -in:chats`;
}

// MARK: Collecting addresses

const underDomain = (d: string, list: string[]): boolean => list.some((x) => d === x || d.endsWith(`.${x}`));

/** Every From/To/Cc address of the mails, counted, minus excluded addresses and domains, automated senders and services. */
export function collect(messages: Pick<MailMessage, 'id' | 'from' | 'to' | 'cc' | 'subject' | 'date'>[], excludeAddresses: string[], excludeDomains: string[]): Sighting[] {
  const seen = new Map<string, Sighting>();
  const skipA = new Set(excludeAddresses.map((a) => a.toLowerCase()));
  const skipD = excludeDomains.map((d) => d.toLowerCase());
  for (const m of messages) {
    const sender = addressOf(m.from);
    for (const header of [m.from, m.to, m.cc]) {
      if (!header) continue;
      for (const piece of splitHeader(header)) {
        const a = addressOf(piece);
        if (!isValidEmail(a)) continue;
        const n = displayNameOf(piece);
        const name = n === a ? '' : n;
        const d = domainOf(a);
        if (skipA.has(a) || isAutomated(a) || underDomain(d, skipD) || underDomain(d, SERVICE_DOMAINS)) continue;
        const s: Sighting = seen.get(a) ?? { address: a, displayName: name, mails: 0, lastDate: m.date, lastSubject: m.subject };
        s.mails += 1;
        if (s.displayName === '' || (s.displayName.includes('@') && name !== '')) s.displayName = name;
        if (m.date >= s.lastDate) { s.lastDate = m.date; s.lastSubject = m.subject; }
        if (a === sender && (s.sentMessageId === undefined || m.date >= (s.sentDate ?? ''))) { s.sentMessageId = m.id; s.sentDate = m.date; }
        seen.set(a, s);
      }
    }
  }
  return [...seen.values()].sort((a, b) => b.mails - a.mails || (a.lastDate < b.lastDate ? 1 : a.lastDate > b.lastDate ? -1 : 0));
}

// MARK: Classifying

/** The host visit a person most likely belongs to: the Contact's organisation, else the mail domain (only when exactly one visit matches). */
export function suggestVisit(address: string, accountId: string | undefined, visits: Visit[]): { visit: Visit; reason: string } | undefined {
  const unique = (vs: Visit[]): Visit | undefined => {
    const open = vs.filter((v) => !v.declined);
    if (open.length === 1) return open[0];
    if (open.length === 0 && vs.length === 1) return vs[0];
    return undefined;
  };
  if (accountId) {
    const v = unique(visits.filter((x) => x.accountId === accountId));
    if (v) return { visit: v, reason: 'same organization' };
  }
  const d = domainOf(address);
  if (!d || FREEMAIL_DOMAINS.has(d)) return undefined;
  const exact = unique(visits.filter((v) => v.domains.includes(d)));
  if (exact) return { visit: exact, reason: 'mail domain' };
  const sub = unique(visits.filter((v) => v.domains.some((x) => d.endsWith(`.${x}`) || x.endsWith(`.${d}`))));
  return sub ? { visit: sub, reason: 'mail domain' } : undefined;
}

function candidateOf(s: Sighting): Candidate {
  return {
    address: s.address, displayName: s.displayName, mails: s.mails, lastDate: s.lastDate, lastSubject: s.lastSubject,
    firstName: '', lastName: '', title: '', organization: '', reason: '', selected: false, hostVisit: '', isFunctionAddress: false,
  };
}

/**
 * Splits the sightings into people missing in Salesforce and Contacts not on any host visit, and suggests the host
 * visit for each. `people`: Salesforce records per address. `skipLeadIds`: leads never to relate to a visit
 * (program participants and converted leads).
 */
export function classify(sightings: Sighting[], people: Record<string, ExistingRecord[]>, visits: Visit[],
  opts: { ignored?: string[]; skipLeadIds?: string[]; query?: string; scannedMails?: number } = {}): ScanResult {
  const linked = new Set(visits.flatMap((v) => v.contactIds));
  const ignored = new Set((opts.ignored ?? []).map((a) => a.toLowerCase()));
  const skipLeads = new Set(opts.skipLeadIds ?? []);
  const fresh: Candidate[] = [];
  const unlinked: Candidate[] = [];
  for (const s of sightings) {
    if (ignored.has(s.address)) continue;
    const records = people[s.address] ?? [];
    const c = candidateOf(s);
    if (records.length === 0) {
      const n = splitName(s.displayName, s.address);
      c.firstName = n.first; c.lastName = n.last; c.sentMessageId = s.sentMessageId;
      const v = suggestVisit(s.address, undefined, visits);
      if (v) { c.hostVisit = visitLabel(v.visit); c.organization = v.visit.organization; } else c.organization = organizationGuess(domainOf(s.address));
      c.selected = isReadyAsLead(c);
      fresh.push(c);
    } else if (records.some((r) => r.kind === 'user')) {
      continue; // a colleague with a Salesforce login
    } else {
      const contacts = records.filter((r) => r.kind === 'contact');
      if (contacts.length) {
        if (contacts.some((r) => linked.has(r.id))) continue;
        c.existing = contacts[0];
        c.organization = contacts[0].accountName ?? '';
        const v = suggestVisit(s.address, contacts[0].accountId, visits);
        if (v) { c.visitId = v.visit.id; c.reason = v.reason; c.selected = true; }
        unlinked.push(c);
      } else {
        const lead = records.find((r) => r.kind === 'lead' && !skipLeads.has(r.id));
        if (lead && !records.some((r) => r.kind === 'lead' && skipLeads.has(r.id))) {
          // a lead that is no participant (e.g. added from these mails): converted to a contact in Salesforce when related
          c.existing = lead;
          c.organization = lead.accountName ?? '';
          const v = suggestVisit(s.address, undefined, visits);
          if (v) { c.visitId = v.visit.id; c.reason = v.reason; c.selected = true; }
          unlinked.push(c);
        }
        // participants (leads on a program) belong to the program, not to a host visit
      }
    }
  }
  const order = (a: Candidate, b: Candidate): number => {
    const am = !!a.visitId || a.hostVisit !== '';
    const bm = !!b.visitId || b.hostVisit !== '';
    if (am !== bm) return am ? -1 : 1;
    const ap = isPrivateAddress(a.address);
    const bp = isPrivateAddress(b.address);
    if (ap !== bp) return ap ? 1 : -1;
    return b.mails - a.mails || (a.lastDate < b.lastDate ? 1 : a.lastDate > b.lastDate ? -1 : 0);
  };
  return { query: opts.query ?? '', scannedMails: opts.scannedMails ?? 0, newPeople: fresh.sort(order), unlinked: unlinked.sort(order), visits };
}

// MARK: AI: names, organisation and job title from the signature

interface Extracted { email: string; firstName?: string; lastName?: string; company?: string; jobTitle?: string; isPerson?: boolean }

/** The end of a mail without the quoted thread: where the signature is (at most `limit` characters). */
export function signatureExcerpt(body: string, limit = 900): string {
  const own = stripQuoted(body).trim();
  return own.split('\n').slice(-30).join('\n').slice(-limit);
}

/** One request for many people. `excerpts`: the signature of their latest mail by address (redacted by the caller). */
export function extractionPrompt(candidates: Candidate[], excerpts: Record<string, string>, tour: TourInfo): { system: string; prompt: string } {
  const program = tour.campaignName ? tour.campaignName : tour.name;
  const system = `You extract contact details for a CRM from email headers and signatures. The emails are about the Fulbright study tour "${program}" to ${tour.city || 'a European city'}: the organizers correspond with institutions, embassies, restaurants and their officials or staff.
For every person return firstName, lastName (family name only, properly capitalized, no titles such as Dr. or Ambassador), company (the full official name of their organization as written in the signature; else derived from the mail domain; empty if a private address), jobTitle (as in the signature, in its language; empty if unknown) and isPerson (false for function or office addresses such as info@, reception, protocol office, newsletters). Use only the given information; leave a field empty rather than guess a name.
Reply as JSON: {"people": [{"email", "firstName", "lastName", "company", "jobTitle", "isPerson"}]} with one entry per input, same email.`;
  const items = candidates.map((c) => {
    let s = `email: ${c.address}\ndisplay name: ${c.displayName === '' ? '(none)' : c.displayName}`;
    if (c.hostVisit) s += `\nmail domain matches host organization: ${c.organization}`;
    const e = excerpts[c.address];
    if (e) s += `\nend of their latest mail:\n${e}`;
    return s;
  });
  return { system, prompt: items.join('\n\n---\n\n') };
}

/** Applies the model's answer; fields it left empty keep what was parsed from the header. Returns how many rows were updated. */
export function applyExtraction(parsed: unknown, candidates: Candidate[]): number {
  const list = (parsed as { people?: unknown } | null)?.people;
  if (!Array.isArray(list)) return 0;
  let n = 0;
  for (const e of list as Extracted[]) {
    if (typeof e?.email !== 'string') continue;
    const c = candidates.find((x) => x.address === e.email.toLowerCase());
    if (!c) continue;
    const t = (v: unknown): string | undefined => (typeof v === 'string' && v.trim() !== '' ? v.trim() : undefined);
    const first = t(e.firstName), last = t(e.lastName), company = t(e.company), title = t(e.jobTitle);
    if (first) c.firstName = normalizeName(first);
    if (last) c.lastName = normalizeName(last);
    if (company && (!isPrivateAddress(c.address) || c.organization === '')) c.organization = company;
    if (title) c.title = title;
    c.isFunctionAddress = e.isPerson === false;
    c.selected = isReadyAsLead(c);
    n++;
  }
  return n;
}

// MARK: Salesforce fields

/**
 * The Lead for a person from the mails (converted to a Contact in Salesforce by hand). `fields` are the API names from
 * the mapping; `allowed` are the Lead fields the org lets this user create (nil = all).
 */
export function leadFields(c: Candidate, o: { tourName: string; greetingField: string; leadSource?: { field: string; value: string }; allowed?: Set<string> }): Record<string, string> {
  const last = c.lastName.trim();
  const company = c.organization.trim();
  let f: Record<string, string> = {
    FirstName: c.firstName.trim().slice(0, 40),
    LastName: (last === '' ? c.address : last).slice(0, 80),
    Email: c.address,
    Company: (company === '' ? '[not provided]' : company).slice(0, 255),
  };
  const title = c.title.trim();
  if (title) f.Title = title.slice(0, 128);
  if (!isPrivateAddress(c.address)) f.Website = domainOf(c.address);
  if (o.greetingField) f[o.greetingField] = defaultGreeting(undefined, c.firstName.trim()).slice(0, 100);
  let note = `Found in the emails of ${o.tourName} (${c.mails} mail${c.mails === 1 ? '' : 's'}, latest: ${c.lastSubject}).`;
  if (c.hostVisit) note += ` Host visit: ${c.hostVisit}. Convert to a contact of this organization and add as contact role.`;
  f.Description = note.slice(0, 32000);
  if (o.leadSource?.field) f[o.leadSource.field] = o.leadSource.value;
  if (o.allowed) f = Object.fromEntries(Object.entries(f).filter(([k]) => o.allowed!.has(k)));
  return f;
}
