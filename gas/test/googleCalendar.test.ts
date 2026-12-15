import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { createCtx } from '../src/server/registry';
import { GoogleCalendar, accountAddress, attendeeCount, deleteSalesforceEvents, eventKey, loadHostVisits, upsertSalesforceEvent } from '../src/services/googleCalendar';
import type { AgendaItem } from '../src/core/types';
import { fakePlatform, json } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const item: AgendaItem = { title: 'Example Embassy', kind: 'Host visit', start: '2027-05-12T07:30:00Z', end: '2027-05-12T09:00:00Z', location: 'Example Street 1', details: 'Speakers: Jane Doe', publicItem: true, opportunityId: '006000000000001AAA' };

describe('Google Calendar events', () => {
  it('builds the event body like the desktop app', () => {
    const b = GoogleCalendar.body({ ...item, tentative: true }, 'Berlin 2027', ['jane.doe@example.com', 'not an email'], 'Europe/Berlin', PROGRAM);
    expect(b).toMatchObject({
      summary: 'Berlin 2027: Example Embassy (tentative)', status: 'tentative', location: 'Example Street 1', description: 'Speakers: Jane Doe',
      start: { dateTime: '2027-05-12T07:30:00Z', timeZone: 'Europe/Berlin' },
      attendees: [{ email: 'jane.doe@example.com' }],
      extendedProperties: { private: { studyTourItem: 'opp-006000000000001AAA', studyTourProgram: PROGRAM } },
    });
    expect(GoogleCalendar.body(item, 'Berlin 2027', [], 'UTC', PROGRAM)).toMatchObject({ summary: 'Berlin 2027: Example Embassy', status: 'confirmed' });
    expect(eventKey({ ...item, opportunityId: undefined })).toBe('item-2027-05-12T07:30:00Z-Example Embassy');
  });

  it('updates an event found by its key, creates it otherwise, and recreates a deleted one', () => {
    const p = fakePlatform();
    const cal = new GoogleCalendar(p);
    p.respond((r) => (r.url.includes('privateExtendedProperty=studyTourItem') ? json({ items: [] }) : undefined));
    p.respond((r) => (r.method === 'post' && r.url.includes('/events?sendUpdates=all') ? json({ id: 'new1' }) : undefined));
    expect(cal.upsertEvent('primary', item, 'Tour', [], 'UTC', PROGRAM)).toBe('new1');
    expect(p.requests.at(-1)?.url).toContain('/calendars/primary/events?sendUpdates=all');

    const p2 = fakePlatform();
    p2.respond((r) => (r.method === 'patch' && r.url.includes('/events/gone') ? json({ error: { message: 'Resource has been deleted' } }, 410) : undefined));
    p2.respond((r) => (r.method === 'post' ? json({ id: 'again' }) : undefined));
    expect(new GoogleCalendar(p2).upsertEvent('primary', { ...item, googleEventId: 'gone' }, 'Tour', [], 'UTC', PROGRAM)).toBe('again');

    const p3 = fakePlatform();
    p3.respond((r) => (r.method === 'patch' ? json({ id: 'known' }) : undefined));
    expect(new GoogleCalendar(p3).upsertEvent('primary', { ...item, googleEventId: 'known' }, 'Tour', [], 'UTC', PROGRAM)).toBe('known');
  });

  it('lists the program events over several pages and ignores cancelled ones; deleting a missing one is fine', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes('pageToken=T2') ? json({ items: [{ id: 'e3', extendedProperties: { private: { studyTourItem: 'opp-3' } } }] }) : undefined));
    p.respond((r) => (r.url.includes('studyTourProgram') ? json({ items: [{ id: 'e1', extendedProperties: { private: { studyTourItem: 'opp-1' } } }, { id: 'e2', status: 'cancelled' }], nextPageToken: 'T2' }) : undefined));
    p.respond((r) => (r.method === 'delete' ? json({ error: { message: 'Not Found' } }, 404) : undefined));
    const cal = new GoogleCalendar(p);
    expect(cal.listProgramEvents('primary', PROGRAM)).toEqual([{ id: 'e1', key: 'opp-1' }, { id: 'e3', key: 'opp-3' }]);
    expect(() => cal.deleteEvent('primary', 'e9')).not.toThrow();
  });

  it('reads the calendar name', () => {
    const p = fakePlatform();
    p.respond(() => json({ summary: 'jane.doe@example.com', items: [] }));
    expect(new GoogleCalendar(p).calendarInfo('primary').summary).toBe('jane.doe@example.com');
  });
});

function sfSetup() {
  const p = fakePlatform();
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' }));
  p.respond((r) => (/\/sobjects\/Opportunity\/describe$/.test(r.url) ? json({ fields: ['Id', 'Visit_Start__c', 'Visit_End__c', 'Visit_Location__c'].map((name) => ({ name })) }) : undefined));
  return { p, ctx: createCtx(p) };
}
const query = (p: ReturnType<typeof fakePlatform>, needle: string, rows: unknown[]) =>
  p.respond((r) => (r.url.includes('/query?q=') && decodeURIComponent(r.url).includes(needle) ? json({ records: rows, totalSize: rows.length }) : undefined));

describe('Salesforce side of the agenda', () => {
  it('loads the host visits with address, own location and speakers', () => {
    const { p, ctx } = sfSetup();
    query(p, 'FROM OpportunityContactRole', [{ OpportunityId: 'A', Contact: { Name: 'Jane Doe', Title: 'Judge' } }, { OpportunityId: 'A', Contact: { Name: 'John Doe' } }]);
    query(p, 'FROM Opportunity', [
      { Id: 'A', Name: 'Court, Berlin, 2027', StageName: 'Closed Won', Account: { Name: 'Example Court', BillingStreet: 'Example Street 1', BillingPostalCode: '10117', BillingCity: 'Berlin', BillingCountry: 'Germany' }, Visit_Start__c: '2027-05-12T09:30:00.000+0000' },
      { Id: 'B', Name: 'Agency', StageName: 'Qualification', Account: { Name: 'Example Agency' }, Visit_Location__c: 'Hall 2', Visit_Start__c: null },
    ]);
    const v = loadHostVisits(ctx.sf, PROGRAM);
    expect(v[0]).toMatchObject({ id: 'A', organization: 'Example Court', location: 'Example Street 1, 10117 Berlin, Germany', visitStart: '2027-05-12T09:30:00Z', speakers: ['Jane Doe, Judge', 'John Doe'] });
    expect(v[1]).toMatchObject({ id: 'B', location: 'Hall 2' });
    expect(v[1].visitStart).toBeUndefined();
    expect(accountAddress({ BillingCity: 'Berlin' })).toBe('Berlin');
  });

  it('counts attendees', () => {
    const { p, ctx } = sfSetup();
    query(p, 'SELECT COUNT() FROM Lead', [1, 2, 3]);
    expect(attendeeCount(ctx.sf, PROGRAM)).toBe(3);
  });

  it('updates an existing Salesforce event, otherwise creates one, and deletes by visit', () => {
    const { p, ctx } = sfSetup();
    const calls: string[] = [];
    p.respond((r) => { if (r.method !== 'get') calls.push(`${r.method} ${r.url.split('/data/')[1]?.replace(/^v[\d.]+\//, '')}`); return undefined; });
    query(p, "WhatId = '006000000000001AAA' AND Subject LIKE", [{ Id: '00U000000000001AAA' }]);
    p.respond((r) => (r.method === 'patch' ? { status: 204, body: '' } : undefined));
    expect(upsertSalesforceEvent(ctx.sf, item, item.opportunityId!, 'Tour_1')).toBe('00U000000000001AAA');
    expect(calls).toEqual(['patch sobjects/Event/00U000000000001AAA']);
    expect(deleteSalesforceEvents(ctx.sf, item.opportunityId!, 'Tour_1')).toBe(0 + 1);
    expect(calls.at(-1)).toContain('delete');

    const f = sfSetup();
    query(f.p, 'FROM Event', []);
    f.p.respond((r) => (r.method === 'post' && r.url.endsWith('/sobjects/Event') ? json({ id: '00U000000000002AAA' }) : undefined));
    expect(upsertSalesforceEvent(f.ctx.sf, item, item.opportunityId!, 'Tour')).toBe('00U000000000002AAA');
    const body = JSON.parse(f.p.requests.find((r) => r.method === 'post')!.body!);
    expect(body).toMatchObject({ Subject: 'Tour: Example Embassy', StartDateTime: item.start, WhatId: item.opportunityId });
  });
});
