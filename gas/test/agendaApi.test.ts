import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { createCtx } from '../src/server/registry';
import { agendaApi } from '../src/server/agendaApi';
import { handlers } from '../src/server/handlers';
import { fakePlatform, json } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const VISIT_A = '006000000000001AAA';
const VISIT_B = '006000000000002AAA';
const TEMPLATE = 'AGENDATEMPLATE1';
const COPY = 'AGENDACOPY12345';
const OLD = 'OLDAGENDA123456';

const FIELDS = {
  Opportunity: ['Id', 'Visit_Start__c', 'Visit_End__c', 'Visit_Location__c'],
  Campaign: ['Id', 'Study_Tour_City__c', 'Drive_Folder__c', 'Agenda_Document__c'],
};

const run = (content: string) => ({ textRun: { content, style: {} } });
const boxTemplate = { slides: [{ objectId: 'p1', pageElements: [{ objectId: 'agenda', shape: { text: { textElements: [run('{{agenda.time}} {{agenda.title}}\n')] } } }] }] };

function setup(o: { template?: unknown; previous?: boolean; calendarGuests?: string[]; stageB?: string; calendarError?: boolean } = {}) {
  const p = fakePlatform({ now: new Date('2027-05-12T06:00:00Z') });
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', agendaTemplateId: TEMPLATE, calendarGuests: o.calendarGuests ?? ['guest@example.com'] }));
  p.scriptProps.set('timeZone', 'UTC');
  const campaign: Record<string, any> = { Id: PROGRAM, Name: 'Berlin 2027', StartDate: '2027-05-10', EndDate: '2027-05-14', Study_Tour_City__c: 'Berlin', Drive_Folder__c: 'https://drive.google.com/drive/folders/TOURFOLDER12345', Agenda_Document__c: o.previous ? `https://docs.google.com/presentation/d/${OLD}/edit` : '' };
  const opps = [
    { Id: VISIT_A, Name: 'Example Court, Berlin, 2027', StageName: 'Closed Won', Account: { Name: 'Example Court', BillingCity: 'Berlin' }, Visit_Start__c: '2027-05-12T09:30:00.000+0000', Visit_End__c: '2027-05-12T11:00:00.000+0000' },
    { Id: VISIT_B, Name: 'Example Agency, Berlin, 2027', StageName: o.stageB ?? 'Qualification', Account: { Name: 'Example Agency' }, Visit_Start__c: '2027-05-13T08:00:00.000+0000' },
    { Id: '006000000000003AAA', Name: 'Example Council, Berlin, 2027', StageName: 'Closed Lost', Account: { Name: 'Example Council' }, Visit_Start__c: '2027-05-13T10:00:00.000+0000' },
    { Id: '006000000000004AAA', Name: 'Example Office, Berlin, 2027', StageName: 'Qualification', Account: { Name: 'Example Office' }, Visit_Start__c: null },
  ];
  const sfCalls: string[] = [];
  p.respond((r) => {
    const m = r.url.match(/\/sobjects\/(\w+)\/describe$/);
    return m && (FIELDS as any)[m[1]] ? json({ fields: (FIELDS as any)[m[1]].map((name: string) => ({ name })) }) : undefined;
  });
  const q = (needle: string, rows: () => unknown[]) => p.respond((r) => (r.url.includes('/query?q=') && decodeURIComponent(r.url).includes(needle) ? json({ records: rows() }) : undefined));
  q('FROM Campaign WHERE Id', () => [campaign]);
  q('FROM OpportunityContactRole', () => []);
  q('FROM Opportunity WHERE CampaignId', () => opps);
  q('FROM Event', () => []);
  p.respond((r) => {
    if (r.url.includes('/sobjects/') && r.method !== 'get') {
      sfCalls.push(`${r.method} ${r.url.split('/sobjects/')[1]}`);
      if (r.method === 'patch') { Object.assign(campaign, JSON.parse(r.body!)); return { status: 204, body: '' }; }
      return json({ id: '00U000000000001AAA' });
    }
    return undefined;
  });
  // Google Calendar
  const events: { method: string; url: string; body: any }[] = [];
  p.respond((r) => {
    if (!r.url.includes('/calendar/v3/')) return undefined;
    if (o.calendarError) return json({ error: { message: 'Calendar API has not been used' } }, 403);
    events.push({ method: r.method ?? 'get', url: r.url, body: r.body ? JSON.parse(r.body) : undefined });
    if (r.method === 'post') return json({ id: `ev${events.length}` });
    if (r.url.includes('studyTourProgram')) return json({ items: [{ id: 'stale', extendedProperties: { private: { studyTourItem: 'opp-006000000000009AAA' } } }] });
    if (r.url.includes('studyTourItem')) return json({ items: [] });
    return json({ summary: 'jane.doe@example.com', items: [] });
  });
  // Drive and Slides
  const drive: string[] = [];
  p.respond((r) => {
    if (r.url.includes(`/files/${TEMPLATE}/copy`)) { drive.push('copy'); return json({ id: COPY }); }
    if (r.url.includes(`/files/${OLD}`) && r.method === 'patch') { drive.push(`rename ${JSON.parse(r.body!).name}`); return json({ id: OLD }); }
    return undefined;
  });
  const slideRequests: any[][] = [];
  p.respond((r) => (r.url.endsWith(':batchUpdate') && r.url.includes('presentations') ? (slideRequests.push(JSON.parse(r.body!).requests), json({})) : undefined));
  p.respond((r) => (r.url.includes('slides.googleapis.com/v1/presentations/') ? json(o.template ?? boxTemplate) : undefined));
  return { p, ctx: createCtx(p), campaign, events, drive, slideRequests, sfCalls };
}

describe('agenda handlers', () => {
  it('are registered', () => {
    for (const n of ['agendaItems', 'syncCalendar', 'generateAgendaSlides', 'todaysPlan']) expect(handlers[n], n).toBeTypeOf('function');
  });

  it('lists the visits with a time, confirmed or tentative, and counts the ones without time', () => {
    const { ctx } = setup();
    const r = agendaApi.agendaItems(ctx, { programId: PROGRAM }) as any;
    expect(r.items.map((i: any) => [i.title, i.tentative ?? false])).toEqual([['Example Court', false], ['Example Agency', true]]);
    expect(r.visitsWithoutTime).toBe(1);   // the declined visit does not count
    expect(r.items[0]).toMatchObject({ start: '2027-05-12T09:30:00Z', end: '2027-05-12T11:00:00Z', opportunityId: VISIT_A });
    expect(r.timeZone).toBe('UTC');
    expect(() => agendaApi.agendaItems(ctx, {})).toThrow(/programId/);
  });

  it("builds today's plan for the team chat", () => {
    const { ctx } = setup();
    const r = agendaApi.todaysPlan(ctx, { programId: PROGRAM }) as any;   // the fake clock is 2027-05-12
    expect(r).toMatchObject({ text: '*Berlin 2027 – today*\n• 09:30 Example Court – Berlin', count: 1, day: '2027-05-12' });
    expect(agendaApi.todaysPlan(ctx, { programId: PROGRAM, day: '2027-05-13' })).toMatchObject({ text: '*Berlin 2027 – today*\n• 08:00 Example Agency (tentative)', count: 1 });
    expect(agendaApi.todaysPlan(ctx, { programId: PROGRAM, day: '2027-06-01' })).toEqual({ text: '', count: 0, day: '2027-06-01' });
  });

  it('syncs Google Calendar and Salesforce Events and cleans up', () => {
    const { ctx, events, sfCalls, p } = setup();
    const r = agendaApi.syncCalendar(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ calendar: 'jane.doe@example.com', google: { updated: 2, removed: 1 }, salesforce: { updated: 2, removed: 0 }, errors: [] });
    const posts = events.filter((e) => e.method === 'post');
    expect(posts.map((e) => e.body.summary)).toEqual(['Berlin 2027: Example Court', 'Berlin 2027: Example Agency (tentative)']);
    expect(posts[0].body.attendees).toEqual([{ email: 'guest@example.com' }]);
    expect(posts[1].body.status).toBe('tentative');
    expect(events.some((e) => e.method === 'delete' && e.url.includes('/events/stale'))).toBe(true);
    expect(sfCalls.filter((c) => c.startsWith('post Event')).length).toBe(2);
    // member data is never logged
    expect(p.logs.join(' ')).not.toMatch(/Example Court/);
  });

  it('reports a failing calendar in plain words', () => {
    const { ctx } = setup({ calendarError: true });
    expect(() => agendaApi.syncCalendar(ctx, { programId: PROGRAM })).toThrow(/Google Calendar/);
  });
});

describe('agenda slides', () => {
  it('copies the template into the tour folder, fills it and links it, keeping the old one', () => {
    const { ctx, drive, slideRequests, campaign } = setup({ previous: true });
    const r = agendaApi.generateAgendaSlides(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ url: `https://docs.google.com/presentation/d/${COPY}/edit`, entries: 2, layout: 'agenda box' });
    expect(drive[0]).toBe('copy');
    expect(drive[1]).toMatch(/^rename Berlin 2027 – Agenda – previous version /);
    expect(JSON.stringify(slideRequests)).toContain('Example Court');
    expect(campaign.Agenda_Document__c).toBe(`https://docs.google.com/presentation/d/${COPY}/edit`);
  });

  it('refuses a template without placeholders before copying anything', () => {
    const { ctx, drive } = setup({ template: { slides: [{ objectId: 'p', pageElements: [] }] } });
    expect(() => agendaApi.generateAgendaSlides(ctx, { programId: PROGRAM })).toThrow(/neither an agenda box/);
    expect(drive).toEqual([]);
  });

  it('needs a template and a tour folder', () => {
    const { ctx } = setup();
    ctx.config.agendaTemplateId = '';
    expect(() => agendaApi.generateAgendaSlides(ctx, { programId: PROGRAM })).toThrow(/No agenda template/);
  });
});
