import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { handlers } from '../src/server/handlers';
import { membersApi } from '../src/server/membersApi';
import { createCtx } from '../src/server/registry';
import { DEFAULT_SCRUB } from '../src/core/types';
import { toCsv } from '../src/core/text';
import { fakePlatform, json } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const OTHER_PROGRAM = '701000000000002AAA';
const L1 = '00Q000000000001AAA'; // attending
const L2 = '00Q000000000002AAA'; // attending
const L3 = '00Q000000000003AAA'; // cancelled
const L4 = '00Q000000000004AAA'; // invited
const L5 = '00Q000000000005AAA'; // attending, converted
const L6 = '00Q000000000006AAA'; // other program
const L7 = '00Q000000000007AAA'; // not in any program, but holds data

const LEAD_FIELDS = ['Id', 'FirstName', 'LastName', 'Email', 'MobilePhone', 'Company', 'Title', 'Birth_Date__c', 'Citizenship__c', 'Identification_Type__c',
  'Identification_Number__c', 'Expiry_Date__c', 'Issuing_Country__c', 'Dietary_Needs__c', 'Emergency_Contact_Name__c', 'Emergency_Contact_Phone__c'];
const SCRUB_FIELDS = ['Birth_Date__c', 'Identification_Type__c', 'Identification_Number__c', 'Expiry_Date__c', 'Issuing_Country__c', 'Emergency_Contact_Name__c', 'Emergency_Contact_Phone__c'];

type Row = Record<string, any>;

const full = (over: Row): Row => ({
  FirstName: 'Jane', LastName: 'Doe', Email: 'jane.doe@example.com', MobilePhone: '+4917612345678', Company: 'Example Org', Title: 'Professor',
  Birth_Date__c: '1990-04-03', Citizenship__c: 'Germany', Identification_Type__c: 'Passport', Identification_Number__c: 'C01X00T47',
  Expiry_Date__c: '2031-01-01', Issuing_Country__c: 'Germany', Dietary_Needs__c: 'vegan', Emergency_Contact_Name__c: 'John Doe',
  Emergency_Contact_Phone__c: '+4930123456', IsConverted: false, ...over,
});

interface Opts { end?: string; now?: string; admin?: boolean; failUpdate?: string[]; failTasks?: boolean; callingCode?: string; noEnd?: boolean }

function setup(o: Opts = {}) {
  const p = fakePlatform({ now: new Date(o.now ?? '2026-10-05T10:00:00Z') });
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({
    salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', defaultCountryCallingCode: o.callingCode ?? '+49',
  }));
  const leads = new Map<string, Row>([
    [L1, full({ Id: L1, FirstName: 'JANE', LastName: 'DOE', Birth_Date__c: '03.04.1990', Expiry_Date__c: '2031-01-01' })],
    [L2, full({ Id: L2, FirstName: 'Max', LastName: 'Abel', Email: 'max.abel@example.com', Identification_Number__c: null, Expiry_Date__c: '2026-10-06' })],
    [L3, full({ Id: L3, FirstName: 'Cancelled', LastName: 'Member', Email: 'cancelled@example.com' })],
    [L4, full({ Id: L4, FirstName: 'Invited', LastName: 'Member', Email: 'invited@example.com', Birth_Date__c: null, Citizenship__c: null, Identification_Type__c: null, Identification_Number__c: null, Expiry_Date__c: null, Issuing_Country__c: null, Emergency_Contact_Name__c: null, Emergency_Contact_Phone__c: null })],
    [L5, full({ Id: L5, FirstName: 'Converted', LastName: 'Member', Email: 'converted@example.com', IsConverted: true })],
    [L6, full({ Id: L6, FirstName: 'Elsewhere', LastName: 'Member', Email: 'elsewhere@example.com' })],
    [L7, full({ Id: L7, FirstName: 'Nowhere', LastName: 'Member', Email: 'nowhere@example.com' })],
  ]);
  const members = [
    { LeadId: L1, CampaignId: PROGRAM, Attendance_Status__c: 'Attending' },
    { LeadId: L2, CampaignId: PROGRAM, Attendance_Status__c: 'Attending' },
    { LeadId: L3, CampaignId: PROGRAM, Attendance_Status__c: 'Cancelled' },
    { LeadId: L4, CampaignId: PROGRAM, Attendance_Status__c: 'Invited' },
    { LeadId: L5, CampaignId: PROGRAM, Attendance_Status__c: 'Attending' },
    { LeadId: L6, CampaignId: OTHER_PROGRAM, Attendance_Status__c: 'Attending' },
  ];
  const state = {
    leads, composites: [] as { method: string; records: Row[] }[], queries: [] as string[], tasks: [] as Row[],
    campaign: { Id: PROGRAM, Name: 'Study Tour Berlin 2026', StartDate: '2026-09-28', EndDate: o.noEnd ? null : (o.end ?? '2026-10-02') } as Row,
  };

  p.respond((r) => {
    const m = r.url.match(/\/sobjects\/(\w+)\/describe$/);
    if (!m) return undefined;
    const fields = m[1] === 'Lead' ? LEAD_FIELDS : m[1] === 'Campaign' ? ['Id', 'Name', 'StartDate', 'EndDate', 'Study_Tour_City__c'] : ['Id'];
    return json({ fields: fields.map((name) => ({ name })) });
  });
  p.respond((r) => (r.url.endsWith('/services/oauth2/userinfo') ? json({ user_id: '005000000000001AAA' }) : undefined));
  p.respond((r) => {
    if (r.method !== 'patch' || !r.url.endsWith('/composite/sobjects')) return undefined;
    const records = JSON.parse(r.body!).records as Row[];
    state.composites.push({ method: 'patch', records });
    return json(records.map((rec) => {
      if (o.failUpdate?.includes(rec.Id)) return { success: false, errors: [{ message: 'Update refused' }] };
      const lead = leads.get(rec.Id)!;
      for (const [k, v] of Object.entries(rec)) if (k !== 'attributes' && k !== 'Id') lead[k] = v;
      return { success: true, id: rec.Id };
    }));
  });
  p.respond((r) => {
    if (r.method !== 'post' || !r.url.endsWith('/composite/sobjects')) return undefined;
    if (o.failTasks) return { status: 400, body: '[{"message":"Tasks are switched off","errorCode":"X"}]' };
    const records = JSON.parse(r.body!).records as Row[];
    state.composites.push({ method: 'post', records });
    state.tasks.push(...records);
    return json(records.map((_, i) => ({ success: true, id: `00T00000000000${i}AAA` })));
  });
  p.respond((r) => {
    if (!r.url.includes('/query?q=')) return undefined;
    const soql = decodeURIComponent(r.url.split('/query?q=')[1]);
    state.queries.push(soql);
    if (/FROM Campaign\b(?!Member)/.test(soql) && !soql.includes('FROM Lead')) return json({ records: [state.campaign] });
    if (soql.includes('FROM PermissionSetAssignment')) return json({ totalSize: o.admin ? 1 : 0, records: [] });
    if (!soql.includes('FROM Lead')) return json({ records: [] });
    let rows = [...leads.values()];
    rows = rows.filter((x) => x.IsConverted === (soql.includes('IsConverted = true')));
    const sub = soql.match(/Id IN \(SELECT LeadId FROM CampaignMember WHERE CampaignId = '(\w+)' AND LeadId != null( AND Attendance_Status__c = '(\w+)')?\)/);
    if (sub) {
      const ids = new Set(members.filter((x) => x.CampaignId === sub[1] && (!sub[3] || x.Attendance_Status__c === sub[3])).map((x) => x.LeadId));
      rows = rows.filter((x) => ids.has(x.Id));
    }
    const filled = soql.match(/AND \(([A-Za-z_0-9]+ != null(?: OR [A-Za-z_0-9]+ != null)*)\)/);
    if (filled) { const fs = filled[1].split(' OR ').map((x) => x.split(' ')[0]); rows = rows.filter((x) => fs.some((f) => x[f] != null && x[f] !== '')); }
    const empty = soql.match(/AND \(([A-Za-z_0-9]+ = null(?: OR [A-Za-z_0-9]+ = null)*)\)/);
    if (empty) { const fs = empty[1].split(' OR ').map((x) => x.split(' ')[0]); rows = rows.filter((x) => fs.some((f) => x[f] == null || x[f] === '')); }
    if (soql.includes('ORDER BY LastName')) rows.sort((a, b) => a.LastName.localeCompare(b.LastName));
    return json(soql.startsWith('SELECT COUNT()') ? { totalSize: rows.length, records: [] } : { records: rows });
  });
  return { p, ctx: createCtx(p), state };
}

const call = (name: string, ctx: ReturnType<typeof createCtx>, args: unknown = {}): any => membersApi[name](ctx, args);

describe('registry', () => {
  it('registers the members handlers under their fixed names without clashes', () => {
    for (const n of ['loadMembers', 'applyMemberChanges', 'memberCounts', 'previewDeletion', 'runDeletion', 'runOrgDeletion', 'attendanceList']) {
      expect(handlers[n], n).toBeTypeOf('function');
    }
  });
  it('refuses a program id that is not a Salesforce id', () => {
    const { ctx } = setup();
    expect(() => call('loadMembers', ctx, { programId: "x' OR Id != null" })).toThrow(/programId/);
    expect(() => call('loadMembers', ctx, {})).toThrow(/programId/);
  });
});

describe('loadMembers', () => {
  it('loads the attending, unconverted members and cleanses them', () => {
    const { ctx, p } = setup();
    const r = call('loadMembers', ctx, { programId: PROGRAM });
    expect(r.participants.map((x: any) => x.id)).toEqual([L2, L1]); // by last name: Abel, DOE
    expect(r.participants[1].values).toMatchObject({ firstName: 'JANE', birthDate: '03.04.1990', passportNumber: 'C01X00T47', emergencyContact: 'John Doe' });
    expect(r.counts).toEqual({ attending: 2, incompletePassports: 1 });
    const changes = r.report.changes.map((c: any) => `${c.participantId}:${c.field}:${c.newValue}`);
    expect(changes).toContain(`${L1}:firstName:Jane`);
    expect(changes).toContain(`${L1}:lastName:Doe`);
    expect(changes).toContain(`${L1}:birthDate:1990-04-03`);
    // Max's document ends before one week after the tour (2026-10-02 + 7 = 2026-10-09) and his number is missing
    const issues = r.report.issues.filter((i: any) => i.participantId === L2).map((i: any) => i.message);
    expect(issues).toContain('Passport / ID number is missing');
    expect(issues.some((m: string) => m.includes('must be valid until at least 2026-10-09'))).toBe(true);
    // nothing was written and no member data was logged
    expect(p.requests.some((x) => x.method === 'patch')).toBe(false);
    expect(p.logs.join('\n')).not.toMatch(/Doe|DOE|Abel|C01X00T47|example\.com/);
  });

  it('uses the configured calling code for phone numbers', () => {
    const { ctx, state } = setup({ callingCode: '+36' });
    state.leads.get(L2)!.MobilePhone = '0301 234567';
    const r = call('loadMembers', ctx, { programId: PROGRAM });
    expect(r.report.changes.find((c: any) => c.participantId === L2 && c.field === 'phone').newValue).toBe('+36301234567');
  });

  it('needs the end date of the program', () => {
    expect(() => call('loadMembers', setup({ noEnd: true }).ctx, { programId: PROGRAM })).toThrow(/no end date/);
  });

  it('asks the database for attendees only, as the desktop app does', () => {
    const { ctx, state } = setup();
    call('loadMembers', ctx, { programId: PROGRAM });
    const q = state.queries.find((x) => x.includes('FROM Lead'))!;
    expect(q).toContain("Id IN (SELECT LeadId FROM CampaignMember WHERE CampaignId = '701000000000001AAA' AND LeadId != null AND Attendance_Status__c = 'Attending')");
    expect(q).toContain('IsConverted = false');
  });
});

describe('memberCounts', () => {
  it('counts attendees and attendees with incomplete identity data', () => {
    const { ctx } = setup();
    expect(call('memberCounts', ctx, { programId: PROGRAM })).toEqual({ attending: 2, incompletePassports: 1 });
  });
});

describe('applyMemberChanges', () => {
  it('writes the chosen fields under their mapped names, dates as ISO, empty values as null', () => {
    const { ctx, state } = setup();
    const r = call('applyMemberChanges', ctx, {
      programId: PROGRAM,
      changes: [
        { participantId: L1, field: 'firstName', newValue: 'Jane', oldValue: 'JANE' },
        { participantId: L1, field: 'birthDate', newValue: '03.04.1990', oldValue: '03.04.1990' },
        { participantId: L1, field: 'dietary', newValue: '' },
        { participantId: L2, field: 'phone', newValue: '+4917600000000' },
      ],
    });
    expect(r).toEqual({ updated: 2, failed: [] });
    const records = state.composites[0].records;
    expect(records).toContainEqual({ attributes: { type: 'Lead' }, Id: L1, FirstName: 'Jane', Birth_Date__c: '1990-04-03', Dietary_Needs__c: null });
    expect(records).toContainEqual({ attributes: { type: 'Lead' }, Id: L2, MobilePhone: '+4917600000000' });
  });

  it('refuses members of other programs, unknown fields, bad dates and edits made in the meantime', () => {
    const { ctx, state } = setup();
    const r = call('applyMemberChanges', ctx, {
      programId: PROGRAM,
      changes: [
        { participantId: L6, field: 'firstName', newValue: 'X' },
        { participantId: L7, field: 'firstName', newValue: 'X' },
        { participantId: L5, field: 'firstName', newValue: 'X' },
        { participantId: L1, field: 'Email__c', newValue: 'x@example.com' },
        { participantId: L2, field: 'birthDate', newValue: 'yesterday' },
        { participantId: L3, field: 'firstName', newValue: 'Cancelled Person', oldValue: 'Somebody else' },
        { participantId: L4, field: 'birthDate', newValue: '0090-04-03' },
      ],
    });
    expect(r.updated).toBe(0);
    expect(r.failed.map((f: any) => f.participantId).sort()).toEqual([L1, L2, L3, L4, L5, L6, L7].sort());
    const msg = (id: string) => r.failed.find((f: any) => f.participantId === id).message;
    expect(msg(L6)).toMatch(/not in the program/);
    expect(msg(L1)).toMatch(/Unknown/);
    expect(msg(L2)).toMatch(/not a valid date/);
    expect(msg(L3)).toMatch(/Changed in the database/);
    expect(msg(L4)).toMatch(/outside the years/);
    expect(state.composites).toHaveLength(0);
    // member data never appears in the messages
    expect(JSON.stringify(r)).not.toMatch(/yesterday|Cancelled Person|Somebody/);
  });

  it('leaves a member untouched when one of its changes is refused, but writes the others', () => {
    const { ctx, state } = setup();
    const r = call('applyMemberChanges', ctx, {
      programId: PROGRAM,
      changes: [{ participantId: L1, field: 'firstName', newValue: 'Jane' }, { participantId: L1, field: 'birthDate', newValue: 'nope' }, { participantId: L2, field: 'firstName', newValue: 'Max' }],
    });
    expect(r.updated).toBe(1);
    expect(state.composites[0].records.map((x) => x.Id)).toEqual([L2]);
    expect(r.failed).toHaveLength(1);
  });

  it('reports a refusal by the database per member', () => {
    const { ctx } = setup({ failUpdate: [L2] });
    const r = call('applyMemberChanges', ctx, { programId: PROGRAM, changes: [{ participantId: L1, field: 'firstName', newValue: 'Jane' }, { participantId: L2, field: 'firstName', newValue: 'Max' }] });
    expect(r).toEqual({ updated: 1, failed: [{ participantId: L2, message: 'Update refused' }] });
  });
});

describe('previewDeletion and runDeletion', () => {
  it('counts all members of the program and those that still hold data', () => {
    const { ctx } = setup();
    // L1-L4 are members (L5 is converted and cannot be changed); L4 holds no data
    expect(call('previewDeletion', ctx, { programId: PROGRAM })).toEqual({ members: 4, withData: 3 });
  });

  it('clears the fixed fields on ALL unconverted members whatever their attendance, and writes the audit Task on each', () => {
    const { ctx, state } = setup();
    const r = call('runDeletion', ctx, { programId: PROGRAM });
    expect(r).toEqual({ cleared: 3, failed: 0, auditTasks: 3 });
    // Jane (attending), Max (attending) and the cancelled member are cleared; the invited member held no data, the
    // converted lead is read-only, the other program's and the unrelated lead are left alone
    const patch = state.composites.find((c) => c.method === 'patch')!.records;
    expect(patch.map((x) => x.Id).sort()).toEqual([L1, L2, L3]);
    for (const rec of patch) {
      expect(Object.keys(rec).filter((k) => k !== 'attributes' && k !== 'Id').sort()).toEqual([...SCRUB_FIELDS].sort());
      for (const f of SCRUB_FIELDS) expect(rec[f]).toBeNull();
    }
    for (const id of [L1, L2, L3]) for (const f of SCRUB_FIELDS) expect(state.leads.get(id)![f]).toBeNull();
    expect(state.leads.get(L1)!.LastName).toBe('DOE'); // names stay
    expect(state.leads.get(L6)!.Identification_Number__c).toBe('C01X00T47');
    expect(state.leads.get(L7)!.Identification_Number__c).toBe('C01X00T47');
    expect(state.leads.get(L5)!.Identification_Number__c).toBe('C01X00T47');
    expect(DEFAULT_SCRUB).toHaveLength(7);
    // the audit Task: same Subject, status, description and scope as the desktop app
    expect(state.tasks).toHaveLength(3);
    expect(state.tasks.map((t) => t.WhoId).sort()).toEqual([L1, L2, L3]);
    expect(state.tasks[0]).toEqual({
      attributes: { type: 'Task' }, WhoId: state.tasks[0].WhoId,
      Subject: 'Data protection: passport data deleted',
      Description: 'Cleared fields: Date of birth, ID type, Passport / ID number, ID expiry date, Issuing country, Emergency contact, Emergency phone.\nScope: Program Study Tour Berlin 2026.\nDeleted by the Fulbright Study Tours app.',
      Status: 'Completed', Priority: 'Normal', ActivityDate: '2026-10-05',
    });
  });

  it('writes audit Tasks only for members that were cleared and counts the others as failed', () => {
    const { ctx, state } = setup({ failUpdate: [L2] });
    expect(call('runDeletion', ctx, { programId: PROGRAM })).toEqual({ cleared: 2, failed: 1, auditTasks: 2 });
    expect(state.tasks.map((t) => t.WhoId).sort()).toEqual([L1, L3]);
  });

  it('still reports what was cleared when the audit records cannot be created', () => {
    const { ctx } = setup({ failTasks: true });
    const r = call('runDeletion', ctx, { programId: PROGRAM });
    expect(r).toMatchObject({ cleared: 3, failed: 0, auditTasks: 0 });
    expect(r.auditError).toMatch(/Tasks are switched off/);
  });

  it('is only available from the day after the last day of the tour', () => {
    const { ctx, state } = setup({ now: '2026-10-02T23:00:00Z', end: '2026-10-02' });
    expect(() => call('runDeletion', ctx, { programId: PROGRAM })).toThrow(/from the day after the last day of the tour \(2026-10-03\)/);
    expect(state.composites).toHaveLength(0);
    expect(call('runDeletion', setup({ now: '2026-10-03T00:00:00Z', end: '2026-10-02' }).ctx, { programId: PROGRAM }).cleared).toBe(3);
  });

  it('does nothing when no member holds data any more', () => {
    const { ctx, state } = setup();
    call('runDeletion', ctx, { programId: PROGRAM });
    state.composites.length = 0;
    expect(call('runDeletion', ctx, { programId: PROGRAM })).toEqual({ cleared: 0, failed: 0, auditTasks: 0 });
    expect(state.composites).toHaveLength(0);
  });
});

describe('runOrgDeletion', () => {
  it('is for Modify All Data only', () => {
    const { ctx, state } = setup({ admin: false });
    expect(() => call('runOrgDeletion', ctx)).toThrow(/Modify All Data/);
    expect(state.composites).toHaveLength(0);
  });

  it('clears every unconverted lead with data, writes the audit Tasks and reports the converted ones it must skip', () => {
    const { ctx, state } = setup({ admin: true });
    const r = call('runOrgDeletion', ctx, {});
    expect(r).toEqual({ cleared: 5, failed: 0, auditTasks: 5, convertedSkipped: 1 });
    expect(state.tasks.every((t) => t.Description.includes('Scope: Org-wide deletion by an administrator.'))).toBe(true);
    expect(state.leads.get(L7)!.Identification_Number__c).toBeNull();
    expect(state.leads.get(L5)!.Identification_Number__c).toBe('C01X00T47'); // converted: read-only
  });
});

describe('attendanceList', () => {
  it('gives the attendance sheet of the desktop app: attendees by last name, one column per tour day', () => {
    const { ctx } = setup();
    const r = call('attendanceList', ctx, { programId: PROGRAM });
    expect(r.title).toBe('Study Tour Berlin 2026 – attendance');
    expect(r.headers).toEqual(['No.', 'Last name', 'First name', 'Organization', 'Phone', 'Day 1', 'Day 2', 'Day 3', 'Day 4']);
    expect(r.rows).toEqual([
      ['1', 'Abel', 'Max', 'Example Org', '+4917612345678', '', '', '', ''],
      ['2', 'DOE', 'JANE', 'Example Org', '+4917612345678', '', '', '', ''],
    ]);
  });

  it('can add the emergency contact columns', () => {
    const { ctx } = setup();
    const r = call('attendanceList', ctx, { programId: PROGRAM, includeEmergency: true });
    expect(r.headers.slice(4, 8)).toEqual(['Phone', 'Emergency contact', 'Emergency phone', 'Day 1']);
    expect(r.rows[0].slice(5, 7)).toEqual(['John Doe', '+4930123456']);
  });

  it('is plain data that becomes a CSV on the page', () => {
    const { ctx } = setup();
    const r = call('attendanceList', ctx, { programId: PROGRAM });
    expect(JSON.parse(JSON.stringify(r))).toEqual(r);
    expect(toCsv([r.headers, ...r.rows], ';').split('\r\n')[1]).toBe('1;Abel;Max;Example Org;+4917612345678;;;;');
  });
});
