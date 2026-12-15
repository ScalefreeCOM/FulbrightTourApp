import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { createCtx } from '../src/server/registry';
import { programApi } from '../src/server/programApi';
import { SF_PROP } from '../src/services/salesforce';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const INSTANCE = 'https://inst.example.my.salesforce.com';
const PROGRAM = '701000000000001AAA';
const NEW_PROGRAM = '701000000000002AAA';
const USER = '005000000000001AAA';

interface Req { method: string; path: string; soql: string; body: any }

const describeOf = (names: string[]) => ({ fields: names.map((name) => ({ name, createable: true, type: 'string' })) });
const records = (...rows: any[]) => ({ records: rows, totalSize: rows.length });
const CAMPAIGN_FIELDS = ['Id', 'Name', 'StartDate', 'EndDate', 'Study_Tour_City__c', 'Drive_Folder__c', 'Agenda_Document__c', 'Knowledge_Base__c'];
const TASK_FIELDS = ['Id', 'Subject', 'ActivityDate', 'Status', 'Study_Tour_Phase__c'];

function setup(opts: { config?: Record<string, string>; tasks?: any[]; handler?: (r: Req) => unknown } = {}) {
  const p: FakePlatform = fakePlatform({ now: new Date('2026-06-01T10:00:00Z') });
  p.scriptProps.set(PROP.config, JSON.stringify({
    salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', driveParentFolderId: 'PARENTFOLDER1234',
    agendaTemplateId: 'TEMPLATEID123456', knowledgeBaseURL: 'https://docs.example.com/document/d/KBDOCUMENT12345/edit', ...opts.config,
  }));
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, INSTANCE);
  const calls: Req[] = [];
  p.respond((req) => {
    if (!req.url.startsWith(INSTANCE)) return undefined;
    const u = new URL(req.url);
    const r: Req = { method: (req.method ?? 'get').toUpperCase(), path: u.pathname.replace('/services/data/v62.0', ''), soql: u.searchParams.get('q') ?? '', body: req.body ? JSON.parse(req.body) : undefined };
    calls.push(r);
    const own = opts.handler?.(r);
    if (own !== undefined) return json(own);
    if (r.path === '/sobjects/Campaign/describe') return json(describeOf(CAMPAIGN_FIELDS));
    if (r.path === '/sobjects/Task/describe') return json(describeOf(TASK_FIELDS));
    if (r.path === '/sobjects/Lead/describe') return json(describeOf(['Birth_Date__c']));
    if (r.path === '/services/oauth2/userinfo') return json({ user_id: USER });
    if (r.soql.includes('FROM Campaign WHERE Id')) return json(records({ Id: PROGRAM, Name: '2026.09 Brussels Study Tour', StartDate: '2026-09-14', EndDate: '2026-09-18', Study_Tour_City__c: 'Brussels', Knowledge_Base__c: 'https://docs.example.com/document/d/KBDOCUMENT12345/edit' }));
    if (r.soql.includes('FROM Task')) return json(records(...(opts.tasks ?? [])));
    if (r.soql.startsWith('SELECT COUNT()')) return json({ totalSize: 7, records: [] });
    if (r.soql.includes('GROUP BY StageName')) return json(records({ StageName: 'Closed Won', n: 2 }));
    if (r.path === '/composite/sobjects') return json(r.body.records.map(() => ({ success: true, id: '00T000000000001AAA' })));
    if (r.method === 'POST' && r.path === '/sobjects/Task') return json({ id: '00T000000000009AAA', success: true });
    if (r.method === 'POST' && r.path === '/sobjects/Campaign') return json({ id: NEW_PROGRAM, success: true });
    if (r.method === 'PATCH') return { status: 204, body: '' };
    return undefined;
  });
  const drive: { method: string; url: string; body?: any }[] = [];
  p.respond((req) => {
    if (!req.url.startsWith('https://www.googleapis.com/drive/v3/files')) return undefined;
    const method = (req.method ?? 'get').toUpperCase();
    drive.push({ method, url: req.url, body: req.body ? JSON.parse(req.body) : undefined });
    if (method === 'GET') return json({ files: [] });
    return json({ id: req.url.includes('/copy') ? 'NEWAGENDA0000001' : 'NEWFOLDER00000001', name: 'x' });
  });
  return { p, ctx: createCtx(p), calls, drive };
}

const taskRow = (id: string, title: string, phase: string, due: string, status = 'Open') => ({ Id: id, Subject: title, ActivityDate: due, Status: status, OwnerId: USER, Owner: { Name: 'Jane Doe' }, Description: '', Study_Tour_Phase__c: phase });

describe('programApi', () => {
  it('has unique, callable handlers for everything the page needs', () => {
    for (const name of ['listPrograms', 'getProgram', 'getOverview', 'saveProgramBasics', 'createProgram', 'previewProgramCopy', 'copyProgram', 'createTourFolder', 'createChecklist', 'listTasks', 'setTaskDone', 'addTask', 'updateTask', 'deleteTask', 'listUsers', 'setProgramLinkValue', 'schemaReport']) {
      expect(programApi[name], name).toBeTypeOf('function');
    }
  });

  it('getOverview: program, progress per phase, metrics, upcoming tasks and links', () => {
    const { ctx } = setup({
      tasks: [
        taskRow('00T000000000001AAA', 'Open registration', '3 Registration', '2026-06-05'),
        taskRow('00T000000000002AAA', 'Close registration', '3 Registration', '2026-05-20'),
        taskRow('00T000000000003AAA', 'Collect photos', '5 Tour Days', '2026-09-14', 'Completed'),
        taskRow('00T000000000004AAA', 'First marketing wave', '2 Program and Promotion', '2026-07-30'),
      ],
    });
    const o = programApi.getOverview(ctx, { programId: PROGRAM }) as any;
    expect(o.program).toMatchObject({ id: PROGRAM, name: '2026.09 Brussels Study Tour', start: '2026-09-14', city: 'Brussels' });
    expect(o.checklistAvailable).toBe(true);
    expect(o.phases).toHaveLength(7);
    expect(o.phases[3]).toMatchObject({ id: 3, done: 0, total: 2, progress: 0, from: '2026-06-30', to: '2026-08-13' });
    expect(o.phases[5]).toMatchObject({ done: 1, total: 1, progress: 1 });
    expect(o.metrics).toMatchObject({ attendees: 7, incompletePassports: 7, openTasks: 3, overdueTasks: 1, hostVisitsTotal: 2 });
    expect(o.metrics.hostVisits).toEqual([{ status: 'Confirmed', count: 2 }]);
    expect(o.upcoming.map((t: any) => t.title)).toEqual(['Open registration']);
    expect(o.links.knowledgeBase).toBe('https://docs.example.com/document/d/KBDOCUMENT12345/edit');
    expect(o.recordUrl).toBe(`${INSTANCE}/${PROGRAM}`);
  });

  it('getProgram: record, links, default knowledge base', () => {
    const { ctx } = setup();
    const r = programApi.getProgram(ctx, { programId: PROGRAM }) as any;
    expect(r.program.name).toBe('2026.09 Brussels Study Tour');
    expect(r.links.driveFolder).toBe('');
    expect(r.defaultKnowledgeBase).toBe('https://docs.example.com/document/d/KBDOCUMENT12345/edit');
    expect(r.recordUrl).toBe(`${INSTANCE}/${PROGRAM}`);
  });

  it('getOverview works without the checklist field', () => {
    const { ctx } = setup({ handler: (r) => (r.path === '/sobjects/Task/describe' ? describeOf(['Id']) : undefined) });
    const o = programApi.getOverview(ctx, { programId: PROGRAM }) as any;
    expect(o.checklistAvailable).toBe(false);
    expect(o.phases.every((p: any) => p.total === 0)).toBe(true);
    expect(o.metrics.openTasks).toBe(0);
  });

  it('rejects a program id that is not a Salesforce id before any call', () => {
    const { ctx, calls } = setup();
    expect(() => programApi.getOverview(ctx, { programId: "701' OR Name != '" })).toThrow(/Invalid program id/);
    expect(() => programApi.listTasks(ctx, {})).toThrow();
    expect(calls).toHaveLength(0);
  });

  it('createProgram: creates the program, its checklist and the tour folder', () => {
    const { ctx, calls, drive } = setup();
    const r = programApi.createProgram(ctx, { name: '2027.09 Brussels Study Tour', start: '2027-09-13', end: '2027-09-17', city: 'Brussels' }) as any;
    expect(r).toMatchObject({ programId: NEW_PROGRAM, tasksCreated: 33, folder: true, problems: [] });
    expect(calls.find((c) => c.method === 'POST' && c.path === '/sobjects/Campaign')!.body.Name).toBe('2027.09 Brussels Study Tour');
    expect(drive.some((d) => d.method === 'POST')).toBe(true);
  });

  it('createProgram: a problem with the folder does not undo the program', () => {
    const { ctx } = setup({ config: { driveParentFolderId: '' } });
    const r = programApi.createProgram(ctx, { name: 'X', start: '2027-09-13', end: '2027-09-17' }) as any;
    expect(r.programId).toBe(NEW_PROGRAM);
    expect(r.folder).toBe(false);
    expect(r.problems).toEqual([expect.stringMatching(/^Tour folder: .*shared Drive folder/)]);
  });

  it('addTask: due date at the end of the phase window, owned by the signed-in user', () => {
    const { ctx, calls } = setup();
    const t = programApi.addTask(ctx, { programId: PROGRAM, phase: 2, title: ' Print flyers ' }) as any;
    expect(t).toMatchObject({ id: '00T000000000009AAA', phase: 2, title: 'Print flyers', done: false, ownerId: USER, dueDate: '2026-08-15' });   // start 2026-09-14 - 30
    expect(calls.find((c) => c.method === 'POST' && c.path === '/sobjects/Task')!.body).toMatchObject({ Subject: 'Print flyers', ActivityDate: '2026-08-15', Study_Tour_Phase__c: '2 Program and Promotion', WhatId: PROGRAM, OwnerId: USER });
    expect(() => programApi.addTask(ctx, { programId: PROGRAM, phase: 9, title: 'x' })).toThrow(/phase/);
    expect(() => programApi.addTask(ctx, { programId: PROGRAM, phase: 2, title: '  ' })).toThrow(/title/);
  });

  it('setTaskDone and updateTask write the Task', () => {
    const { ctx, calls } = setup();
    programApi.setTaskDone(ctx, { taskId: '00T000000000001AAA', done: true });
    programApi.updateTask(ctx, { taskId: '00T000000000001AAA', title: 'New title', dueDate: '2026-08-01', ownerId: '005000000000002AAA' });
    const patches = calls.filter((c) => c.method === 'PATCH');
    expect(patches[0].body).toEqual({ Status: 'Completed' });
    expect(patches[1].body).toEqual({ Subject: 'New title', ActivityDate: '2026-08-01', OwnerId: '005000000000002AAA' });
    expect(() => programApi.setTaskDone(ctx, { taskId: '00T000000000001AAA', done: 'yes' })).toThrow();
  });

  it('createChecklist is idempotent', () => {
    const plan = programApi.createChecklist(setup().ctx, { programId: PROGRAM }) as any;
    expect(plan).toMatchObject({ created: 33, existing: 0 });
  });

  it('setProgramLinkValue writes the knowledge base and refuses other links', () => {
    const { ctx, calls } = setup();
    expect(programApi.setProgramLinkValue(ctx, { programId: PROGRAM, key: 'knowledgeBase', url: ' https://docs.example.com/document/d/OTHERKB1234567/edit ' })).toEqual({ key: 'knowledgeBase', url: 'https://docs.example.com/document/d/OTHERKB1234567/edit' });
    expect(calls.find((c) => c.method === 'PATCH')!.body).toEqual({ Knowledge_Base__c: 'https://docs.example.com/document/d/OTHERKB1234567/edit' });
    expect(() => programApi.setProgramLinkValue(ctx, { programId: PROGRAM, key: 'knowledgeBase', url: 'http://example.com' })).toThrow(/https/);
    expect(() => programApi.setProgramLinkValue(ctx, { programId: PROGRAM, key: 'whatsappGroup', url: 'https://example.com' })).toThrow(/Unknown program link/);
  });

  it('does not log data', () => {
    const { p, ctx } = setup();
    programApi.createProgram(ctx, { name: 'Secret Tour Name', start: '2027-09-13', end: '2027-09-17' });
    expect(p.logs.join('\n')).not.toContain('Secret');
  });
});
