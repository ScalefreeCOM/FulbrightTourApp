import { HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import type { AgendaItem, HostVisit } from '../core/types';
import { normalizeIso } from '../core/agendaFromVisits';
import { fieldNames } from './salesforceProgram';
import { SalesforceClient } from './salesforce';

/**
 * Google Calendar v3 (REST, scope `calendar.events`) and the Salesforce side of the agenda (host visits, Events).
 * Port of GoogleClient.upsertEvent / deleteEvent and SalesforceClient.hostVisits / upsertEvent / deleteEvent.
 * The web app keeps no agenda of its own, so events are found again by private extended properties:
 * `studyTourItem=opp-<Opportunity id>` (as in the desktop app) and `studyTourProgram=<Campaign id>` (to clean up the
 * events of visits that were declined or lost their time).
 */

type Json = Record<string, any>;

const API = 'https://www.googleapis.com/calendar/v3/calendars';
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export const eventKey = (item: AgendaItem): string => (item.opportunityId ? `opp-${item.opportunityId}` : `item-${item.start}-${item.title}`);

export interface CalendarEventRef { id: string; key: string }

export class GoogleCalendar {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post' | 'patch' | 'delete', url: string, body?: unknown): Json | null {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status >= 400) throw new HttpError('Google Calendar', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : null;
  }

  private cal(id: string): string { return `${API}/${encodeURIComponent(id)}`; }

  /** The calendar the app writes to (the account's email for the primary calendar), also a check that it can be reached. */
  calendarInfo(calendarId: string): { id: string; summary: string } {
    // the events list names its calendar; allowed by the calendar.events scope, unlike calendars.get
    const r = this.call('get', `${this.cal(calendarId)}/events?maxResults=1`) ?? {};
    const summary = typeof r.summary === 'string' ? r.summary : calendarId;
    return { id: summary, summary };
  }

  static body(item: AgendaItem, tourName: string, attendees: string[], tz: string, programId: string): Json {
    return {
      summary: `${tourName}: ${item.title}` + (item.tentative === true ? ' (tentative)' : ''),
      location: item.location,
      description: item.details,
      start: { dateTime: item.start, timeZone: tz },
      end: { dateTime: item.end, timeZone: tz },
      status: item.tentative === true ? 'tentative' : 'confirmed',
      attendees: attendees.filter((a) => EMAIL_RE.test(a)).map((email) => ({ email })),
      extendedProperties: { private: { studyTourItem: eventKey(item), studyTourProgram: programId } },
    };
  }

  private findByKey(calendarId: string, key: string): string | undefined {
    const r = this.call('get', `${this.cal(calendarId)}/events?privateExtendedProperty=${encodeURIComponent(`studyTourItem=${key}`)}&maxResults=1`);
    return (r?.items as Json[] | undefined)?.[0]?.id as string | undefined;
  }

  /** Creates or updates the event of an entry and invites the guests. Unconfirmed entries are tentative. Returns the event id. */
  upsertEvent(calendarId: string, item: AgendaItem, tourName: string, attendees: string[], tz: string, programId: string): string {
    const body = GoogleCalendar.body(item, tourName, attendees, tz, programId);
    const existing = item.googleEventId ?? this.findByKey(calendarId, eventKey(item));
    if (existing) {
      try {
        const r = this.call('patch', `${this.cal(calendarId)}/events/${encodeURIComponent(existing)}?sendUpdates=all`, body);
        return (r?.id as string) ?? existing;
      } catch (e) {
        if (!(e instanceof HttpError && (e.status === 404 || e.status === 410))) throw e;
      }
    }
    const r = this.call('post', `${this.cal(calendarId)}/events?sendUpdates=all`, body);
    return (r?.id as string) ?? '';
  }

  deleteEvent(calendarId: string, eventId: string): void {
    try { this.call('delete', `${this.cal(calendarId)}/events/${encodeURIComponent(eventId)}?sendUpdates=all`); }
    catch (e) { if (!(e instanceof HttpError && (e.status === 404 || e.status === 410))) throw e; }
  }

  /** The events this app made for a program (found by the program property). */
  listProgramEvents(calendarId: string, programId: string): CalendarEventRef[] {
    const out: CalendarEventRef[] = [];
    let token = '';
    for (let guard = 0; guard < 20; guard++) {
      const r = this.call('get', `${this.cal(calendarId)}/events?privateExtendedProperty=${encodeURIComponent(`studyTourProgram=${programId}`)}&maxResults=250${token ? `&pageToken=${encodeURIComponent(token)}` : ''}`) ?? {};
      for (const e of (r.items as Json[] | undefined) ?? []) {
        if (typeof e.id === 'string' && e.status !== 'cancelled') out.push({ id: e.id, key: String(e.extendedProperties?.private?.studyTourItem ?? '') });
      }
      token = typeof r.nextPageToken === 'string' ? r.nextPageToken : '';
      if (!token) break;
    }
    return out;
  }
}

// MARK: Salesforce: host visits and Events

const str = (v: unknown): string => (typeof v === 'string' ? v : '');

/** "Street, Postal code City, Country" from an Account's billing address. */
export function accountAddress(acc: Json | undefined): string {
  const v = (k: string) => str(acc?.[k]).trim();
  const city = [v('BillingPostalCode'), v('BillingCity')].filter(Boolean).join(' ');
  return [v('BillingStreet').replace(/\n/g, ', '), city, v('BillingCountry')].filter(Boolean).join(', ');
}

/** The program's host visits (Opportunities) with time, address and speakers (contact role "Official"). */
export function loadHostVisits(sf: SalesforceClient, programId: string): HostVisit[] {
  const m = sf.mapping;
  const opp = fieldNames(sf, 'Opportunity');
  const hasLocation = opp.has(m.get('hostVisit.location'));
  const rel = m.get('hostVisit.recipientRelationship');
  const select = ['Id', 'Name', 'StageName', 'AccountId', 'Account.Name', m.get('hostVisit.visitStart'), m.get('hostVisit.visitEnd'), m.get('hostVisit.listDeadline'),
    m.get('hostVisit.recipient'), `${rel}.Name`, `${rel}.Email`, `${rel}.${m.get('contact.greeting')}`,
    'Account.BillingStreet', 'Account.BillingPostalCode', 'Account.BillingCity', 'Account.BillingCountry', ...(hasLocation ? [m.get('hostVisit.location')] : [])];
  const rows = sf.query(`SELECT ${select.join(', ')} FROM Opportunity WHERE CampaignId = '${sf.esc(programId)}' ORDER BY ${m.get('hostVisit.visitStart')} NULLS LAST, Name`);
  const speakers = officialSpeakers(sf, rows.map((r) => str(r.Id)).filter(Boolean));
  return rows.map((r) => {
    const recipient = (r[rel] ?? {}) as Json;
    const own = hasLocation ? str(r[m.get('hostVisit.location')]).trim() : '';
    const id = str(r.Id);
    return {
      id, name: str(r.Name), stage: str(r.StageName), accountId: str(r.AccountId) || undefined,
      organization: str((r.Account as Json | undefined)?.Name),
      visitStart: normalizeIso(str(r[m.get('hostVisit.visitStart')])), visitEnd: normalizeIso(str(r[m.get('hostVisit.visitEnd')])),
      listDeadline: str(r[m.get('hostVisit.listDeadline')]) || undefined,
      recipientId: str(r[m.get('hostVisit.recipient')]) || undefined,
      recipientName: str(recipient.Name), recipientEmail: str(recipient.Email), recipientGreeting: str(recipient[m.get('contact.greeting')]),
      location: own === '' ? accountAddress(r.Account as Json | undefined) : own,
      speakers: speakers[id] ?? [], documents: [],
    } satisfies HostVisit;
  });
}

/** Contacts linked to the visits with the contact role "Official": the speakers ("Name, Title"), per Opportunity. */
function officialSpeakers(sf: SalesforceClient, ids: string[]): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  for (let i = 0; i < ids.length; i += 100) {
    const list = ids.slice(i, i + 100).map((x) => `'${sf.esc(x)}'`).join(',');
    for (const r of sf.query(`SELECT OpportunityId, Contact.Name, Contact.Title FROM OpportunityContactRole WHERE OpportunityId IN (${list}) AND Role = '${sf.esc(sf.mapping.get('hostVisit.officialRoleValue'))}' ORDER BY IsPrimary DESC, Contact.LastName`)) {
      const c = r.Contact as Json | undefined;
      if (!c || typeof c.Name !== 'string') continue;
      const title = str(c.Title).trim();
      (out[str(r.OpportunityId)] ??= []).push(title === '' ? c.Name : `${c.Name}, ${title}`);
    }
  }
  return out;
}

/** Number of attendees (members of the program whose attendance status is "attending"). */
export function attendeeCount(sf: SalesforceClient, programId: string): number {
  const m = sf.mapping;
  return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN (SELECT LeadId FROM CampaignMember WHERE CampaignId = '${sf.esc(programId)}' AND LeadId != null AND ${m.get('programMember.attendanceStatus')} = '${sf.esc(m.get('programMember.attendingValue'))}')`);
}

/** Attendees' names by lower-cased email (for feedback forms that collect emails). Held in memory only. */
export function attendeeNamesByEmail(sf: SalesforceClient, programId: string): Record<string, string> {
  const m = sf.mapping;
  const out: Record<string, string> = {};
  for (const r of sf.query(`SELECT Lead.Name, Lead.Email FROM CampaignMember WHERE CampaignId = '${sf.esc(programId)}' AND LeadId != null AND ${m.get('programMember.attendanceStatus')} = '${sf.esc(m.get('programMember.attendingValue'))}'`)) {
    const l = r.Lead as Json | undefined;
    if (l && str(l.Email) !== '' && str(l.Name) !== '') out[str(l.Email).toLowerCase()] = str(l.Name);
  }
  return out;
}

/** Creates or updates the Salesforce Event of an entry (on the visit, else on the program). Returns the Event id. */
export function upsertSalesforceEvent(sf: SalesforceClient, item: AgendaItem, whatId: string, tourName: string): string {
  const fields: Json = {
    Subject: `${tourName}: ${item.title}`.slice(0, 255),
    StartDateTime: item.start, EndDateTime: item.end, Location: item.location.slice(0, 255), Description: item.details, WhatId: whatId,
  };
  // an event this app made for the visit already exists: update it instead of creating a duplicate
  const existing = item.opportunityId
    ? sf.query(`SELECT Id FROM Event WHERE WhatId = '${sf.esc(item.opportunityId)}' AND Subject LIKE '${SalesforceClient.likeEsc(tourName)}:%' ORDER BY CreatedDate LIMIT 1`)[0]?.Id as string | undefined
    : undefined;
  if (existing) {
    try { sf.call('PATCH', `/sobjects/Event/${existing}`, fields); return existing; }
    catch (e) { if (!(e instanceof HttpError && e.status === 404)) throw e; }
  }
  return (sf.call('POST', '/sobjects/Event', fields) as Json).id as string;
}

/** Deletes the Events this app made for a visit (declined or without a time). Returns how many. */
export function deleteSalesforceEvents(sf: SalesforceClient, opportunityId: string, tourName: string): number {
  const rows = sf.query(`SELECT Id FROM Event WHERE WhatId = '${sf.esc(opportunityId)}' AND Subject LIKE '${SalesforceClient.likeEsc(tourName)}:%'`);
  for (const r of rows) {
    try { sf.call('DELETE', `/sobjects/Event/${str(r.Id)}`); }
    catch (e) { if (!(e instanceof HttpError && e.status === 404)) throw e; }
  }
  return rows.length;
}
