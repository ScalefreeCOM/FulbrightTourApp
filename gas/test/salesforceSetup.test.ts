import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../src/core/config';
import { DEFAULT_MAPPING, Mapping } from '../src/core/mapping';
import { DEFAULT_TASKS, taskKey } from '../src/core/phasePlan';
import { SF_PROP, SalesforceClient } from '../src/services/salesforce';
import { Drive } from '../src/services/drive';
import * as setup from '../src/services/salesforceSetup';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const INSTANCE = 'https://inst.example.my.salesforce.com';
const PROGRAM = '701000000000001AAA';
const NEW_PROGRAM = '701000000000002AAA';
const config = {
  ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY',
  driveParentFolderId: 'PARENTFOLDER1234', agendaTemplateId: 'TEMPLATEID123456', knowledgeBaseURL: 'https://docs.example.com/document/d/KBDOCUMENT12345/edit',
};

interface Req { method: string; path: string; soql: string; body: any }

/** Answers Salesforce REST calls from a function; `undefined` = no answer, `{ __status }` = error status. */
function sfFake(p: FakePlatform, handler: (r: Req) => unknown) {
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, INSTANCE);
  const calls: Req[] = [];
  p.respond((req) => {
    if (!req.url.startsWith(INSTANCE)) return undefined;
    const u = new URL(req.url);
    const r: Req = { method: (req.method ?? 'get').toUpperCase(), path: u.pathname.replace('/services/data/v62.0', ''), soql: u.searchParams.get('q') ?? '', body: req.body ? JSON.parse(req.body) : undefined };
    calls.push(r);
    const out = handler(r) as any;
    if (out === undefined) return undefined;
    if (out && typeof out === 'object' && '__status' in out) return { status: out.__status, body: JSON.stringify([{ message: out.message ?? 'error' }]) };
    return json(out);
  });
  return calls;
}

const describeOf = (names: string[], extra: Record<string, any> = {}) => ({ fields: names.map((name) => ({ name, createable: true, type: 'string', ...extra[name] })) });
const records = (...rows: any[]) => ({ records: rows, totalSize: rows.length });

function client(p: FakePlatform, mapping = new Mapping()) { return new SalesforceClient(p, config, mapping); }

const TASK_FIELDS = ['Id', 'Subject', 'ActivityDate', 'Status', 'OwnerId', 'Description', 'WhatId', 'Study_Tour_Phase__c'];
const campaignRow = { Id: PROGRAM, Name: '2026.09 Brussels Study Tour', StartDate: '2026-09-14', EndDate: '2026-09-18', Study_Tour_City__c: 'Brussels' };
const CAMPAIGN_FIELDS = ['Id', 'Name', 'StartDate', 'EndDate', 'Study_Tour_City__c', 'Study_Tour_Topic__c', 'Drive_Folder__c', 'Agenda_Document__c', 'Knowledge_Base__c'];

describe('programs', () => {
  it('lists Study Tour programs with a start date, as configured in the mapping', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => (r.soql.includes('FROM Campaign') ? records({ Id: PROGRAM, Name: 'A' }, { Id: NEW_PROGRAM, Name: 'B' }) : undefined));
    expect(setup.listPrograms(client(p))).toEqual([{ id: PROGRAM, name: 'A' }, { id: NEW_PROGRAM, name: 'B' }]);
    expect(calls[0].soql).toBe("SELECT Id, Name FROM Campaign WHERE Type = 'Study Tour' AND StartDate != null ORDER BY StartDate DESC LIMIT 200");
  });

  it('saves name, dates and city, and validates them first', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => {
      if (r.path.endsWith('/describe')) return describeOf(CAMPAIGN_FIELDS);
      if (r.method === 'PATCH') return null;
      if (r.soql.includes('FROM Campaign')) return records(campaignRow);
      return undefined;
    });
    const sf = client(p);
    expect(() => setup.saveProgramBasics(sf, PROGRAM, { name: ' ', start: '2026-09-14', end: '2026-09-18', city: '' })).toThrow(/name/);
    expect(() => setup.saveProgramBasics(sf, PROGRAM, { name: 'X', start: '2026-09-18', end: '2026-09-14', city: '' })).toThrow(/before/);
    expect(() => setup.saveProgramBasics(sf, 'x', { name: 'X', start: '2026-09-14', end: '2026-09-18', city: '' })).toThrow(/Invalid program id/);
    const r = setup.saveProgramBasics(sf, PROGRAM, { name: ' New name ', start: '2026-09-14', end: '2026-09-18', city: ' Brussels ' });
    const patch = calls.find((c) => c.method === 'PATCH')!;
    expect(patch.path).toBe(`/sobjects/Campaign/${PROGRAM}`);
    expect(patch.body).toEqual({ Name: 'New name', StartDate: '2026-09-14', EndDate: '2026-09-18', Study_Tour_City__c: 'Brussels' });
    expect(r.name).toBe('2026.09 Brussels Study Tour');
  });

  it('creates a program with type, dates, city and the shared knowledge base', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => {
      if (r.path === '/sobjects/Campaign/describe') return describeOf(CAMPAIGN_FIELDS);
      if (r.method === 'POST' && r.path === '/sobjects/Campaign') return { id: NEW_PROGRAM, success: true };
      return undefined;
    });
    const id = setup.createProgram(client(p), { name: '2027.09 Brussels Study Tour', start: '2027-09-13', end: '2027-09-17', city: 'Brussels' });
    expect(id).toBe(NEW_PROGRAM);
    expect(calls.find((c) => c.method === 'POST')!.body).toEqual({
      Name: '2027.09 Brussels Study Tour', IsActive: true, Type: 'Study Tour', StartDate: '2027-09-13', EndDate: '2027-09-17',
      Knowledge_Base__c: config.knowledgeBaseURL, Study_Tour_City__c: 'Brussels',
    });
  });

  it('refuses a link that is not https and clears with an empty value', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => (r.path.endsWith('/describe') ? describeOf(CAMPAIGN_FIELDS) : r.method === 'PATCH' ? null : undefined));
    const sf = client(p);
    expect(() => setup.setLink(sf, PROGRAM, 'knowledgeBase', 'javascript:alert(1)')).toThrow(/https/);
    setup.setLink(sf, PROGRAM, 'knowledgeBase', '');
    expect(calls.find((c) => c.method === 'PATCH')!.body).toEqual({ Knowledge_Base__c: null });
  });
});

describe('checklist', () => {
  function taskOrg(existing: any[]) {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => {
      if (r.path === '/sobjects/Task/describe') return describeOf(TASK_FIELDS);
      if (r.path === '/sobjects/Campaign/describe') return describeOf(CAMPAIGN_FIELDS);
      if (r.path === '/services/oauth2/userinfo') return { user_id: '005000000000001AAA' };
      if (r.soql.includes('FROM Task')) return records(...existing);
      if (r.soql.includes('FROM Campaign')) return records(campaignRow);
      if (r.path === '/composite/sobjects') return r.body.records.map((_: any, i: number) => ({ success: true, id: `00T${String(i).padStart(15, '0')}` }));
      return undefined;
    });
    return { p, calls, sf: client(p) };
  }

  const row = (id: string, title: string, phase: string, extra: any = {}) => ({ Id: id, Subject: title, ActivityDate: '2026-06-01', Status: 'Open', OwnerId: '005000000000001AAA', Owner: { Name: 'Jane Doe' }, Description: '', Study_Tour_Phase__c: phase, ...extra });

  it('lists the checklist with phase, done flag, owner and the plan role', () => {
    const { sf, calls } = taskOrg([
      row('00T000000000001AAA', 'Book city tour', '4 Submissions and Logistics', { Status: 'Completed' }),
      row('00T000000000002AAA', 'Own task', '2 Program and Promotion', { Description: 'note' }),
      row('00T000000000003AAA', 'Odd phase', 'Unknown'),
    ]);
    const tasks = setup.listTasks(sf, PROGRAM, 4);
    expect(calls.at(-1)!.soql).toContain("Study_Tour_Phase__c = '4 Submissions and Logistics'");
    expect(tasks).toHaveLength(2);
    expect(tasks[0]).toMatchObject({ phase: 4, done: true, role: 'City Tour', offsetDays: -30, ownerName: 'Jane Doe', dueDate: '2026-06-01' });
    expect(tasks[1]).toMatchObject({ phase: 2, done: false, role: '', notes: 'note' });
  });

  it('returns no tasks when the phase field is not deployed', () => {
    const p = fakePlatform();
    sfFake(p, (r) => (r.path === '/sobjects/Task/describe' ? describeOf(['Id', 'Subject']) : undefined));
    expect(setup.listTasks(client(p), PROGRAM)).toEqual([]);
  });

  it('creates the default plan with due dates from the tour dates, owned by the signed-in user', () => {
    const { sf, calls } = taskOrg([]);
    const r = setup.createDefaultChecklist(sf, PROGRAM);
    expect(r).toEqual({ created: DEFAULT_TASKS.length, existing: 0, failed: [] });
    const recs = calls.find((c) => c.path === '/composite/sobjects')!.body.records as any[];
    expect(recs).toHaveLength(DEFAULT_TASKS.length);
    expect(recs[0]).toMatchObject({ attributes: { type: 'Task' }, Subject: 'Create program, set dates and city', ActivityDate: '2026-05-27', Status: 'Open', Priority: 'Normal', Study_Tour_Phase__c: '0 Setup', WhatId: PROGRAM, OwnerId: '005000000000001AAA' });
    const wrap = recs.find((x) => x.Subject === 'Scrub passport data (database + exports)');
    expect(wrap).toMatchObject({ Study_Tour_Phase__c: '6 Wrap-up', ActivityDate: '2026-10-02' });   // tour end 2026-09-18 + 14
  });

  it('is idempotent: only creates the tasks that are missing', () => {
    const existing = DEFAULT_TASKS.slice(0, 30).map((t, i) => row(`00T${String(i).padStart(15, '0')}`, t.title.toUpperCase(), ['0 Setup', '1 Host Outreach', '2 Program and Promotion', '3 Registration', '4 Submissions and Logistics', '5 Tour Days', '6 Wrap-up'][t.phase]));
    const { sf, calls } = taskOrg(existing);
    const r = setup.createDefaultChecklist(sf, PROGRAM);
    expect(r).toEqual({ created: 3, existing: 30, failed: [] });
    const created = calls.find((c) => c.path === '/composite/sobjects')!.body.records as any[];
    expect(created.map((x) => taskKey(6, x.Subject))).toEqual(DEFAULT_TASKS.slice(30).map((t) => taskKey(t.phase, t.title)));

    const all = taskOrg(DEFAULT_TASKS.map((t, i) => row(`00T${String(i).padStart(15, '0')}`, t.title, ['0 Setup', '1 Host Outreach', '2 Program and Promotion', '3 Registration', '4 Submissions and Logistics', '5 Tour Days', '6 Wrap-up'][t.phase])));
    expect(setup.createDefaultChecklist(all.sf, PROGRAM)).toEqual({ created: 0, existing: DEFAULT_TASKS.length, failed: [] });
    expect(all.calls.some((c) => c.path === '/composite/sobjects')).toBe(false);
  });

  it('reports tasks that failed to save', () => {
    const p = fakePlatform();
    sfFake(p, (r) => {
      if (r.path === '/sobjects/Task/describe') return describeOf(TASK_FIELDS);
      if (r.path === '/sobjects/Campaign/describe') return describeOf(CAMPAIGN_FIELDS);
      if (r.path === '/services/oauth2/userinfo') return { __status: 403 };
      if (r.soql.includes('FROM Task')) return records();
      if (r.soql.includes('FROM Campaign')) return records(campaignRow);
      if (r.path === '/composite/sobjects') return r.body.records.map((x: any, i: number) => (i === 1 ? { success: false, errors: [{ message: 'REQUIRED_FIELD_MISSING' }] } : { success: true, id: '00T000000000001AAA' }));
      return undefined;
    });
    const r = setup.createDefaultChecklist(client(p), PROGRAM);
    expect(r.created).toBe(DEFAULT_TASKS.length - 1);
    expect(r.failed).toEqual([`${DEFAULT_TASKS[1].title}: REQUIRED_FIELD_MISSING`]);
  });

  it('updates only the given fields and validates ids and dates', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => (r.method === 'PATCH' ? null : undefined));
    const sf = client(p);
    setup.updateTask(sf, '00T000000000001AAA', { done: true, dueDate: '2026-07-01', ownerId: '005000000000002AAA' });
    expect(calls[0]).toMatchObject({ method: 'PATCH', path: '/sobjects/Task/00T000000000001AAA', body: { Status: 'Completed', ActivityDate: '2026-07-01', OwnerId: '005000000000002AAA' } });
    setup.updateTask(sf, '00T000000000001AAA', { done: false, title: ' New ' });
    expect(calls[1].body).toEqual({ Status: 'Open', Subject: 'New' });
    expect(() => setup.updateTask(sf, 'nope', { done: true })).toThrow(/Invalid task id/);
    expect(() => setup.updateTask(sf, '00T000000000001AAA', { dueDate: '1.2.2026' })).toThrow(/date/);
    expect(() => setup.updateTask(sf, '00T000000000001AAA', { title: '' })).toThrow(/title/);
    expect(calls).toHaveLength(2);
  });

  it('delete ignores a task that is already gone', () => {
    const p = fakePlatform();
    sfFake(p, (r) => (r.method === 'DELETE' ? { __status: 404 } : undefined));
    expect(() => setup.deleteTask(client(p), '00T000000000001AAA')).not.toThrow();
    const p2 = fakePlatform();
    sfFake(p2, (r) => (r.method === 'DELETE' ? { __status: 403, message: 'no access' } : undefined));
    expect(() => setup.deleteTask(client(p2), '00T000000000001AAA')).toThrow(/no access/);
  });

  it('lists active users with lower-case emails', () => {
    const p = fakePlatform();
    sfFake(p, (r) => (r.soql.includes('FROM User') ? records({ Id: '005000000000001AAA', Name: 'Jane Doe', Email: 'Jane.Doe@Example.com' }) : undefined));
    expect(setup.activeUsers(client(p))).toEqual([{ id: '005000000000001AAA', name: 'Jane Doe', email: 'jane.doe@example.com' }]);
  });
});

describe('tour folder', () => {
  function driveOrg(programFields: Record<string, string> = {}, existing: { folder?: boolean; agenda?: boolean } = {}) {
    const p = fakePlatform();
    const sfCalls = sfFake(p, (r) => {
      if (r.path === '/sobjects/Campaign/describe') return describeOf(CAMPAIGN_FIELDS);
      if (r.soql.includes('FROM Campaign')) return records({ ...campaignRow, ...programFields });
      if (r.method === 'PATCH') return null;
      return undefined;
    });
    const drive: { method: string; url: string; body?: any }[] = [];
    p.respond((req) => {
      if (!req.url.startsWith('https://www.googleapis.com/drive/v3/files')) return undefined;
      const method = (req.method ?? 'get').toUpperCase();
      drive.push({ method, url: req.url, body: req.body ? JSON.parse(req.body) : undefined });
      if (method === 'GET') {
        const q = decodeURIComponent(new URL(req.url).searchParams.get('q') ?? '');
        if (existing.folder && q.includes("mimeType = 'application/vnd.google-apps.folder'")) return json({ files: [{ id: 'EXISTINGFOLDER001', name: 'x' }] });
        if (existing.agenda && q.includes("mimeType = 'application/vnd.google-apps.presentation'")) return json({ files: [{ id: 'EXISTINGAGENDA001', name: 'x' }] });
        return json({ files: [] });
      }
      if (req.url.includes('/copy')) return json({ id: 'NEWAGENDA0000001', name: 'copy' });
      return json({ id: 'NEWFOLDER00000001', name: 'folder' });
    });
    return { p, sf: client(p), sfCalls, drive };
  }

  it('creates the folder named like the program, copies the template into it and links both on the program', () => {
    const { p, sf, sfCalls, drive } = driveOrg();
    const r = setup.setUpTourFolder(sf, new Drive(p), config, PROGRAM);
    expect(r).toMatchObject({ folderId: 'NEWFOLDER00000001', agendaId: 'NEWAGENDA0000001', createdFolder: true, createdAgenda: true });
    const create = drive.find((d) => d.method === 'POST' && !d.url.includes('/copy'))!;
    expect(create.body).toEqual({ name: '2026.09 Brussels Study Tour', mimeType: 'application/vnd.google-apps.folder', parents: ['PARENTFOLDER1234'] });
    const copy = drive.find((d) => d.url.includes('/TEMPLATEID123456/copy'))!;
    expect(copy.body).toEqual({ name: '2026.09 Brussels Study Tour – Agenda', parents: ['NEWFOLDER00000001'] });
    const patches = sfCalls.filter((c) => c.method === 'PATCH').map((c) => c.body);
    expect(patches).toEqual([{ Drive_Folder__c: 'https://drive.google.com/drive/folders/NEWFOLDER00000001' }, { Agenda_Document__c: 'https://docs.google.com/presentation/d/NEWAGENDA0000001/edit' }]);
  });

  it('reuses what the program already links: nothing is created or written', () => {
    const { p, sf, sfCalls, drive } = driveOrg({ Drive_Folder__c: 'https://drive.google.com/drive/folders/LINKEDFOLDER0001', Agenda_Document__c: 'https://docs.google.com/presentation/d/LINKEDAGENDA00001/edit' });
    const r = setup.setUpTourFolder(sf, new Drive(p), config, PROGRAM);
    expect(r).toMatchObject({ folderId: 'LINKEDFOLDER0001', agendaId: 'LINKEDAGENDA00001', createdFolder: false, createdAgenda: false });
    expect(drive).toHaveLength(0);
    expect(sfCalls.some((c) => c.method === 'PATCH')).toBe(false);
  });

  it('after a partial run, reuses the same-named folder and agenda and only writes the links', () => {
    const { p, sf, sfCalls, drive } = driveOrg({}, { folder: true, agenda: true });
    const r = setup.setUpTourFolder(sf, new Drive(p), config, PROGRAM);
    expect(r).toMatchObject({ folderId: 'EXISTINGFOLDER001', agendaId: 'EXISTINGAGENDA001', createdFolder: false, createdAgenda: false });
    expect(drive.every((d) => d.method === 'GET')).toBe(true);
    expect(sfCalls.filter((c) => c.method === 'PATCH')).toHaveLength(2);
  });

  it('needs the shared folder in the configuration', () => {
    const { p, sf } = driveOrg();
    expect(() => setup.setUpTourFolder(sf, new Drive(p), { ...config, driveParentFolderId: '' }, PROGRAM)).toThrow(/shared Drive folder/);
  });
});

describe('overview metrics', () => {
  it('counts attendees, incomplete passports and host visits by status', () => {
    const p = fakePlatform();
    const calls = sfFake(p, (r) => {
      if (r.path === '/sobjects/Lead/describe') return describeOf(['Birth_Date__c', 'Citizenship__c', 'Identification_Type__c', 'Identification_Number__c', 'Expiry_Date__c', 'Issuing_Country__c']);
      if (r.soql.startsWith('SELECT COUNT() FROM Lead WHERE IsConverted = false AND (')) return { totalSize: 4, records: [] };
      if (r.soql.startsWith('SELECT COUNT() FROM Lead')) return { totalSize: 31, records: [] };
      if (r.soql.includes('GROUP BY StageName')) return records({ StageName: 'Closed Won', n: 3 }, { StageName: 'Proposal', n: 1 }, { StageName: 'Negotiation', n: 2 }, { StageName: 'Closed Lost', n: 1 }, { StageName: 'Qualification', n: 2 });
      return undefined;
    });
    const m = setup.overviewMetrics(client(p), PROGRAM);
    expect(m.attendees).toBe(31);
    expect(m.incompletePassports).toBe(4);
    expect(m.hostVisits).toEqual([{ status: 'Identified', count: 2 }, { status: 'In discussion', count: 3 }, { status: 'Confirmed', count: 3 }, { status: 'Declined', count: 1 }]);
    expect(m.hostVisitsTotal).toBe(9);
    expect(calls.find((c) => c.soql.startsWith('SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN'))!.soql).toContain("Attendance_Status__c = 'Attending'");
  });

  it('answers null for a metric that cannot be read', () => {
    const p = fakePlatform();
    sfFake(p, () => ({ __status: 400, message: 'INVALID_FIELD' }));
    const m = setup.overviewMetrics(client(p), PROGRAM);
    expect(m).toEqual({ attendees: null, incompletePassports: null, hostVisits: [], hostVisitsTotal: null });
  });
});

describe('copy a program', () => {
  const OLD_OPP = '006000000000001AAA', OLD_OPP2 = '006000000000002AAA';
  function copyOrg() {
    const p = fakePlatform();
    const created: { object: string; records: any[] }[] = [];
    const calls = sfFake(p, (r) => {
      if (r.path === '/sobjects/Campaign/describe') {
        return describeOf(['Id', 'Name', 'StartDate', 'EndDate', 'ParentId', 'Type', 'Status', 'IsActive', 'Study_Tour_City__c', 'Drive_Folder__c', 'Knowledge_Base__c'], { Id: { createable: false } });
      }
      if (r.path === '/sobjects/Opportunity/describe') {
        return describeOf(['Id', 'Name', 'StageName', 'CloseDate', 'Description', 'CampaignId', 'AccountId', 'Visit_Start__c', 'Budget_Confirmed__c'], { Id: { createable: false }, Budget_Confirmed__c: { type: 'boolean' } });
      }
      if (r.soql.includes('COUNT() FROM Campaign WHERE Name')) return { totalSize: r.soql.includes('Taken') ? 1 : 0, records: [] };
      if (r.soql.includes('FROM Campaign WHERE Id')) return records({ Id: PROGRAM, Name: '2026.09 Brussels Study Tour', StartDate: '2026-09-14', ParentId: null, Type: 'Study Tour', Status: 'Completed', IsActive: false, Study_Tour_City__c: 'Brussels', Drive_Folder__c: 'https://drive.example.com/old', Knowledge_Base__c: null });
      if (r.method === 'POST' && r.path === '/sobjects/Campaign') return { id: NEW_PROGRAM, success: true };
      if (r.method === 'POST' && r.path === '/sobjects/CampaignMemberStatus') return { id: '01Y000000000001AAA', success: true };
      if (r.soql.includes('SortOrder, IsDefault')) return records({ Label: 'Sent', SortOrder: 1, IsDefault: true, HasResponded: false }, { Label: 'Attending', SortOrder: 3, IsDefault: false, HasResponded: true });
      if (r.soql.includes('SELECT Id, Label FROM CampaignMemberStatus')) return records({ Id: 'x', Label: 'Sent' });
      if (r.soql.includes('IsDefault FROM CampaignMemberStatus')) return records({ Id: '01Y000000000009AAA', IsDefault: false });
      if (r.method === 'PATCH') return null;
      if (r.soql.includes('FROM Opportunity WHERE CampaignId')) return records(
        { Id: OLD_OPP, Name: '2026.09 Brussels Study Tour – Example Ministry', StageName: 'Closed Won', CloseDate: '2026-08-01', Description: null, AccountId: '001000000000001AAA', Visit_Start__c: '2026-09-15T09:00:00.000+0000', Budget_Confirmed__c: true, attributes: { type: 'Opportunity' } },
        { Id: OLD_OPP2, Name: 'Example Agency', StageName: 'Closed Lost', CloseDate: null, Description: 'Busy that week.', AccountId: '001000000000002AAA' });
      if (r.soql.includes('FROM OpportunityContactRole')) return records({ OpportunityId: OLD_OPP, ContactId: '003000000000001AAA', Role: 'Official', IsPrimary: true }, { OpportunityId: OLD_OPP2, ContactId: '003000000000002AAA', Role: null, IsPrimary: false });
      if (r.path === '/composite/sobjects') {
        created.push({ object: r.body.records[0].attributes.type, records: r.body.records });
        return r.body.records.map((_: any, i: number) => ({ success: true, id: `${r.body.records[0].attributes.type === 'Opportunity' ? '006' : '00K'}00000000010${i}AAA` }));
      }
      return undefined;
    });
    return { sf: client(p), calls, created };
  }

  it('copies the program, its member statuses, host visits and their contact roles', () => {
    const { sf, calls, created } = copyOrg();
    const r = setup.copyProgram(sf, PROGRAM, { name: ' 2027.09 Brussels Study Tour ', start: '2027-09-13', end: '2027-09-17' });
    expect(r).toEqual({ programId: NEW_PROGRAM, visits: 2, contactRoles: 2, statuses: 1, failed: [] });

    const campaign = calls.find((c) => c.method === 'POST' && c.path === '/sobjects/Campaign')!.body;
    expect(campaign).toEqual({ Type: 'Study Tour', Study_Tour_City__c: 'Brussels', Name: '2027.09 Brussels Study Tour', StartDate: '2027-09-13', EndDate: '2027-09-17', IsActive: true, Knowledge_Base__c: config.knowledgeBaseURL });

    expect(calls.find((c) => c.path === '/sobjects/CampaignMemberStatus')!.body).toEqual({ CampaignId: NEW_PROGRAM, Label: 'Attending', HasResponded: true, SortOrder: 100 });
    expect(calls.some((c) => c.method === 'PATCH' && c.path === '/sobjects/CampaignMemberStatus/01Y000000000009AAA' && c.body.IsDefault === true)).toBe(true);

    const opps = created.find((c) => c.object === 'Opportunity')!.records;
    expect(opps[0]).toMatchObject({ Name: '2027.09 Brussels Study Tour – Example Ministry', CampaignId: NEW_PROGRAM, StageName: 'Qualification', CloseDate: '2027-07-31', AccountId: '001000000000001AAA' });
    expect(opps[0].Visit_Start__c).toBeUndefined();
    expect(opps[0].Budget_Confirmed__c).toBeUndefined();
    expect(opps[0].Description).toMatch(/^Copied from “2026.09 Brussels Study Tour – Example Ministry”/);
    expect(opps[1]).toMatchObject({ Name: 'Example Agency', CloseDate: '2027-09-17' });
    expect(opps[1].Description).toMatch(/Busy that week\.$/);

    const roles = created.find((c) => c.object === 'OpportunityContactRole')!.records;
    expect(roles).toEqual([
      { attributes: { type: 'OpportunityContactRole' }, OpportunityId: '006000000000100AAA', ContactId: '003000000000001AAA', IsPrimary: true, Role: 'Official' },
      { attributes: { type: 'OpportunityContactRole' }, OpportunityId: '006000000000101AAA', ContactId: '003000000000002AAA', IsPrimary: false },
    ]);
  });

  it('refuses a name that is taken and invalid input', () => {
    const { sf } = copyOrg();
    expect(() => setup.copyProgram(sf, PROGRAM, { name: 'Taken', start: '2027-09-13', end: '2027-09-17' })).toThrow(/already exists/);
    expect(() => setup.copyProgram(sf, PROGRAM, { name: '', start: '2027-09-13', end: '2027-09-17' })).toThrow(/name/);
    expect(() => setup.copyProgram(sf, PROGRAM, { name: 'X', start: 'soon', end: '2027-09-17' })).toThrow(/dates/);
  });

  it('previews what would be copied', () => {
    const p = fakePlatform();
    sfFake(p, (r) => {
      if (r.soql.includes('FROM Opportunity WHERE CampaignId')) return records({ Id: OLD_OPP, StageName: 'Closed Won' }, { Id: OLD_OPP2, StageName: 'Closed Lost' });
      if (r.soql.includes('COUNT() FROM OpportunityContactRole')) return { totalSize: 5, records: [] };
      if (r.soql.includes('COUNT() FROM ContentDocumentLink')) return { totalSize: 3, records: [] };
      if (r.soql.includes('FROM CampaignMemberStatus')) return records({ Label: 'Invited' }, { Label: 'Attending' });
      return undefined;
    });
    expect(setup.previewProgramCopy(client(p), PROGRAM)).toEqual({ visits: 2, declined: 1, contactRoles: 5, files: 3, memberStatuses: ['Invited', 'Attending'] });
  });
});

describe('schema check', () => {
  it('covers every custom field of the mapping and only mapping keys', () => {
    const m = new Mapping();
    const keys = new Set(setup.SCHEMA_KEYS);
    expect(keys.size).toBe(setup.SCHEMA_KEYS.length);
    for (const k of setup.SCHEMA_KEYS) expect(DEFAULT_MAPPING[k], k).toBeTypeOf('string');
    const covered = new Set(setup.schemaFields(m).map((f) => `${f.object}.${f.name}`));
    for (const f of m.customFields()) expect(covered.has(`${f.object}.${f.field}`), `${f.object}.${f.field}`).toBe(true);
  });

  it('uses the names of an org-specific mapping and skips fields mapped to nothing', () => {
    const m = new Mapping({ program: { feedbackForm: 'Survey_Link__c' }, member: { phone: 'Phone', dietary: '' } });
    const fields = setup.schemaFields(m);
    expect(fields.find((f) => f.key === 'program.feedbackForm')).toMatchObject({ object: 'Campaign', name: 'Survey_Link__c', isCustom: true });
    expect(fields.find((f) => f.key === 'member.phone')).toMatchObject({ isCustom: false });
    expect(fields.find((f) => f.key === 'member.dietary')).toBeUndefined();
    expect(fields.find((f) => f.key === 'task.phase')).toMatchObject({ object: 'Task', metadataObject: 'Activity' });
  });

  it('reports missing fields, telling "not created" from "no access"', () => {
    const p = fakePlatform();
    const all = setup.schemaFields(new Mapping());
    const calls = sfFake(p, (r) => {
      const m = r.path.match(/^\/sobjects\/(\w+)\/describe$/);
      if (m) {
        const have = all.filter((f) => f.object === m[1]).map((f) => f.name).filter((n) => n !== 'Drive_Folder__c' && n !== 'Study_Tour_Topic__c');
        return describeOf(have);
      }
      if (r.path === '/tooling/query') return records({ DeveloperName: 'Drive_Folder', TableEnumOrId: 'Campaign' });
      return undefined;
    });
    const report = setup.schemaReport(client(p));
    expect(report.total).toBe(all.length);
    expect(report.ok).toBe(all.length - 2);
    expect(report.missing).toEqual([
      { object: 'Campaign', field: 'Drive_Folder__c', custom: true, problem: 'noAccess' },
      { object: 'Campaign', field: 'Study_Tour_Topic__c', custom: true, problem: 'notCreated' },
    ]);
    expect(calls.filter((c) => c.path === '/tooling/query')).toHaveLength(1);
  });

  it('still reports when the Tooling API is closed to the user', () => {
    const p = fakePlatform();
    sfFake(p, (r) => {
      if (r.path.endsWith('/describe')) return describeOf([]);
      if (r.path === '/tooling/query') return { __status: 403 };
      return undefined;
    });
    const report = setup.schemaReport(client(p));
    expect(report.ok).toBe(0);
    expect(report.missing.every((x) => x.problem === 'notCreated')).toBe(true);
  });
});
