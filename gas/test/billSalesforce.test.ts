import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../src/core/config';
import { Mapping } from '../src/core/mapping';
import { SF_PROP, SalesforceClient } from '../src/services/salesforce';
import { SalesforceScope, blockedFields, cleanRecord, createSalesforceIntegration, fromObject, soqlRefusal, stripBlocked, withLimit } from '../src/services/bill/salesforce';
import { ToolRegistry } from '../src/services/bill/tools';
import { fakePlatform, json } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const OTHER = '701000000000002AAA';
const OPP = '006000000000001AAA';
const OPP_OTHER = '006000000000002AAA';
const LEAD = '00Q000000000001AAA';
const BASE = 'https://inst.example.my.salesforce.com/services/data/v62.0';

function setup() {
  const p = fakePlatform();
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  const sf = new SalesforceClient(p, { ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com' }, new Mapping());
  const soql: string[] = [];
  /** Answers SOQL by the first matching entry: [substring of the query, records]. */
  const queries: [string, unknown[], number?][] = [];
  p.respond((r) => {
    if (!r.url.startsWith(`${BASE}/query?q=`)) return undefined;
    const q = decodeURIComponent(r.url.slice(`${BASE}/query?q=`.length));
    soql.push(q);
    const hit = queries.find(([needle]) => q.includes(needle));
    const records = hit ? hit[1] : [];
    return json({ totalSize: hit?.[2] ?? records.length, done: true, records });
  });
  return { p, sf, soql, queries, integration: createSalesforceIntegration(sf) };
}

const tool = (i: ReturnType<typeof createSalesforceIntegration>, name: string) => i.tools.find((t) => t.spec.name === name)!;
const ctx = { callId: 'call-1', scope: { programId: PROGRAM, programName: 'Example Tour 2027' } };

const OPP_DESCRIBE = {
  label: 'Opportunity',
  fields: [
    { name: 'Id', label: 'ID', type: 'id', createable: false, updateable: false, nillable: false },
    { name: 'Name', label: 'Name', type: 'string', createable: true, updateable: true, nillable: false, nameField: true },
    { name: 'StageName', label: 'Stage', type: 'picklist', createable: true, updateable: true, nillable: false, picklistValues: [{ value: 'Closed Won', active: true }, { value: 'Old', active: false }] },
    { name: 'CampaignId', label: 'Campaign', type: 'reference', referenceTo: ['Campaign'], createable: true, updateable: true, nillable: true },
    { name: 'CreatedDate', label: 'Created', type: 'datetime', createable: false, updateable: false, nillable: false },
  ],
};
const LEAD_DESCRIBE = {
  label: 'Lead',
  fields: [
    { name: 'LastName', label: 'Last Name', type: 'string', createable: true, updateable: true, nillable: false, nameField: true },
    { name: 'FirstName', label: 'First Name', type: 'string', createable: true, updateable: true, nillable: true },
    { name: 'Identification_Number__c', label: 'ID number', type: 'string', createable: true, updateable: true, nillable: true },
    { name: 'Emergency_Contact_Name__c', label: 'Emergency', type: 'string', createable: true, updateable: true, nillable: true },
  ],
};

describe('passport guard', () => {
  const blocked = blockedFields(new Mapping());

  it('blocks the fields that are deleted after the tour, from the mapping', () => {
    expect(blocked.has('identification_number__c')).toBe(true);
    expect(blocked.has('birth_date__c')).toBe(true);
    expect(blocked.has('emergency_contact_phone__c')).toBe(true);
    expect(blocked.has('lastname')).toBe(false);
  });

  it('refuses queries that name them, also through relationships and aggregates, and FIELDS(ALL)', () => {
    expect(soqlRefusal('SELECT Id, Identification_Number__c FROM Lead', blocked)).toMatch(/identification_number__c/);
    expect(soqlRefusal('SELECT Id FROM CampaignMember WHERE Lead.Birth_Date__c = null', blocked)).toMatch(/birth_date__c/);
    expect(soqlRefusal('SELECT MAX(Expiry_Date__c) FROM Lead', blocked)).toMatch(/expiry_date__c/);
    expect(soqlRefusal('SELECT FIELDS( ALL ) FROM Lead LIMIT 1', blocked)).toMatch(/FIELDS/);
    expect(soqlRefusal('SELECT FIELDS(CUSTOM) FROM Lead', blocked)).toMatch(/FIELDS/);
    expect(soqlRefusal('SELECT Id, FirstName, LastName FROM Lead', blocked)).toBeNull();
  });

  it('strips blocked fields from results at any depth', () => {
    expect(stripBlocked({ Id: 'x', Birth_Date__c: '2000-01-01', Lead: { Passport: 1, Identification_Number__c: 'C01', Name: 'Jane Doe' }, list: [{ Expiry_Date__c: 'x', a: 1 }] }, blocked))
      .toEqual({ Id: 'x', Lead: { Passport: 1, Name: 'Jane Doe' }, list: [{ a: 1 }] });
  });
});

describe('query helpers', () => {
  it('adds a limit except for counts and queries that have one', () => {
    expect(withLimit('SELECT Id FROM Lead;')).toBe('SELECT Id FROM Lead LIMIT 200');
    expect(withLimit('SELECT Id FROM Lead LIMIT 5')).toBe('SELECT Id FROM Lead LIMIT 5');
    expect(withLimit('select id from lead limit 5 offset 10')).toBe('select id from lead limit 5 offset 10');
    expect(withLimit('SELECT COUNT() FROM Lead')).toBe('SELECT COUNT() FROM Lead');
  });
  it('finds the object and drops attributes', () => {
    expect(fromObject('SELECT Id FROM Opportunity WHERE x = 1')).toBe('Opportunity');
    expect(cleanRecord({ attributes: { type: 'Lead' }, Id: '1', Account: { attributes: {}, Name: 'n' } })).toEqual({ Id: '1', Account: { Name: 'n' } });
  });
});

describe('salesforce tools: reading', () => {
  it('describes an object without the blocked fields', () => {
    const { p, integration } = setup();
    p.respond((r) => (r.url === `${BASE}/sobjects/Lead/describe` ? json(LEAD_DESCRIBE) : undefined));
    const out = tool(integration, 'salesforce_describe').run({ object: 'Lead' }, null, ctx);
    const names = out.content.fields.map((f: any) => f.name);
    expect(names).toEqual(['LastName', 'FirstName']);
    expect(out.content.fields[0]).toMatchObject({ createable: true, required: true });
    expect(() => tool(integration, 'salesforce_describe').run({ object: 'Lead; DROP' }, null, ctx)).toThrow(/Invalid object/);
  });

  it('lists the queryable objects when none is given', () => {
    const { p, integration } = setup();
    p.respond((r) => (r.url === `${BASE}/sobjects` ? json({ sobjects: [{ name: 'Lead', label: 'Lead', queryable: true }, { name: 'LeadHistory', queryable: true }, { name: 'Other', queryable: false }] }) : undefined));
    expect(tool(integration, 'salesforce_describe').run({}, null, ctx).content.objects).toEqual([{ name: 'Lead', label: 'Lead' }]);
  });

  it('runs a limited query, returns names as link titles and never the passport fields', () => {
    const { integration, soql, queries } = setup();
    queries.push(['FROM Lead', [{ attributes: { type: 'Lead' }, Id: LEAD, FirstName: 'Jane', LastName: 'Doe', Birth_Date__c: '2000-01-01' }]]);
    const out = tool(integration, 'salesforce_query').run({ soql: 'SELECT Id, FirstName, LastName FROM Lead' }, null, ctx);
    expect(soql[0]).toBe('SELECT Id, FirstName, LastName FROM Lead LIMIT 200');
    expect(out.content.records).toEqual([{ Id: LEAD, FirstName: 'Jane', LastName: 'Doe' }]);
    expect(out.summary).toBe('Queried Lead — 1 record');
    expect(out.links).toEqual([{ title: 'Jane Doe', url: `https://inst.example.my.salesforce.com/${LEAD}` }]);
  });

  it('refuses writes and passport fields in queries', () => {
    const { integration, soql } = setup();
    const q = tool(integration, 'salesforce_query');
    expect(() => q.run({ soql: 'DELETE FROM Lead' }, null, ctx)).toThrow(/Only SELECT/);
    expect(() => q.run({ soql: 'SELECT Identification_Number__c FROM Lead' }, null, ctx)).toThrow(/passport/);
    expect(soql).toEqual([]);
  });

  it('counts', () => {
    const { integration, queries } = setup();
    queries.push(['COUNT()', [], 70]);
    expect(tool(integration, 'salesforce_query').run({ soql: 'SELECT COUNT() FROM Lead' }, null, ctx).summary).toBe('Counted Lead — 70');
  });

  it('offers no delete tool', () => {
    const { integration } = setup();
    expect(integration.tools.map((t) => t.spec.name)).toEqual(['salesforce_describe', 'salesforce_query', 'salesforce_create', 'salesforce_update']);
    expect(new ToolRegistry([integration]).validationErrors()).toEqual([]);
  });
});

describe('salesforce tools: changes', () => {
  function withDescribes() {
    const s = setup();
    s.p.respond((r) => (r.url === `${BASE}/sobjects/Opportunity/describe` ? json(OPP_DESCRIBE) : r.url === `${BASE}/sobjects/Lead/describe` ? json(LEAD_DESCRIBE) : undefined));
    return s;
  }

  it('plans an update with the current values, names instead of ids, and targets with the destination of a move', () => {
    const s = withDescribes();
    s.queries.push(['FROM Opportunity WHERE Id IN', [{ Id: OPP, Name: 'Example Ministry 2027', StageName: 'Proposal', CampaignId: PROGRAM }]]);
    s.queries.push(['FROM Campaign WHERE Id IN', [{ Id: PROGRAM, Name: 'Example Tour 2027' }]]);
    const t = tool(s.integration, 'salesforce_update');
    const plan = t.plan!({ object: 'Opportunity', updates: [{ id: OPP, fields: { StageName: 'Closed Won', CampaignId: OTHER } }] }, ctx);
    expect(plan.title).toBe('May I proceed to update 1 Opportunity record?');
    expect(plan.rows).toEqual([
      { object: 'Opportunity', record: 'Example Ministry 2027', field: 'CampaignId', old: 'Example Tour 2027', new: OTHER },
      { object: 'Opportunity', record: 'Example Ministry 2027', field: 'StageName', old: 'Proposal', new: 'Closed Won' },
    ]);
    expect(plan.targets).toEqual([
      { kind: 'existing', system: 'salesforce', object: 'Opportunity', id: OPP },
      { kind: 'new', system: 'salesforce', object: 'Opportunity', fields: { CampaignId: OTHER } },
    ]);
  });

  it('rejects unknown, read-only and blocked fields and duplicate ids', () => {
    const s = withDescribes();
    const t = tool(s.integration, 'salesforce_update');
    const upd = (fields: object, id = OPP) => ({ object: 'Opportunity', updates: [{ id, fields }] });
    expect(() => t.plan!(upd({ Nope__c: 1 }), ctx)).toThrow(/no field\(s\) Nope__c/);
    expect(() => t.plan!(upd({ CreatedDate: 'x' }), ctx)).toThrow(/cannot be set: CreatedDate/);
    expect(() => tool(s.integration, 'salesforce_update').plan!({ object: 'Lead', updates: [{ id: LEAD, fields: { Identification_Number__c: 'C01' } }] }, ctx)).toThrow(/Passport and emergency-contact fields cannot be written/);
    expect(() => t.plan!({ object: 'Opportunity', updates: [{ id: OPP, fields: { Name: 'a' } }, { id: OPP, fields: { Name: 'b' } }] }, ctx)).toThrow(/only once/);
    expect(() => t.plan!(upd({ Name: 'a' }, "x' OR Id != '"), ctx)).toThrow(/Invalid record id/);
    expect(() => t.plan!({ object: 'Opportunity', updates: [] }, ctx)).toThrow(/No updates/);
  });

  it('runs an approved update through the composite API and reports what failed, with names', () => {
    const s = withDescribes();
    let body: any;
    s.p.respond((r) => {
      if (r.url !== `${BASE}/composite/sobjects` || r.method !== 'patch') return undefined;
      body = JSON.parse(r.body!);
      return json([{ id: OPP, success: true }, { id: OPP_OTHER, success: false, errors: [{ message: `Cannot update ${LEAD}`, statusCode: 'FIELD_CUSTOM_VALIDATION_EXCEPTION' }] }]);
    });
    s.queries.push(['FROM Lead WHERE Id IN', [{ Id: LEAD, FirstName: 'Jane', LastName: 'Doe' }]]);
    const t = tool(s.integration, 'salesforce_update');
    const plan = { title: 't', rows: [], warnings: [], targets: [], payload: { object: 'Opportunity', updates: [{ id: OPP, fields: { StageName: 'Closed Won' } }, { id: OPP_OTHER, fields: { StageName: 'Closed Won' } }] } };
    const out = t.run({}, plan, ctx);
    expect(body).toEqual({ allOrNone: false, records: [{ attributes: { type: 'Opportunity' }, Id: OPP, StageName: 'Closed Won' }, { attributes: { type: 'Opportunity' }, Id: OPP_OTHER, StageName: 'Closed Won' }] });
    expect(out.summary).toBe('Updated 1 Opportunity record, 1 failed (Cannot update “Jane Doe”)');
    expect(out.content.succeeded).toEqual([OPP]);
    expect(out.content.failed).toHaveLength(1);
  });

  it('plans a create: required fields first, no blocked fields', () => {
    const s = withDescribes();
    const t = tool(s.integration, 'salesforce_create');
    expect(() => t.plan!({ object: 'Opportunity', records: [{ CampaignId: PROGRAM }] }, ctx)).toThrow(/Required Opportunity fields are missing: Name \(Name\), StageName \(Stage\)/);
    expect(() => t.plan!({ object: 'Lead', records: [{ LastName: 'Doe', Emergency_Contact_Name__c: 'x' }] }, ctx)).toThrow(/cannot be written/);
    const plan = t.plan!({ object: 'Opportunity', records: [{ Name: 'Example Ministry 2028', StageName: 'Qualification', CampaignId: PROGRAM }] }, ctx);
    expect(plan.title).toBe('May I proceed to create 1 Opportunity record?');
    expect(plan.rows.map((r) => r.field)).toEqual(['CampaignId', 'Name', 'StageName']);
    expect(plan.rows[0].record).toBe('Example Ministry 2028');
    expect(plan.targets).toEqual([{ kind: 'new', system: 'salesforce', object: 'Opportunity', fields: { Name: 'Example Ministry 2028', StageName: 'Qualification', CampaignId: PROGRAM } }]);
  });

  it('warns when a new account has the name of an existing one', () => {
    const s = setup();
    s.p.respond((r) => (r.url === `${BASE}/sobjects/Account/describe` ? json({ label: 'Account', fields: [{ name: 'Name', label: 'Account Name', type: 'string', nameField: true, createable: true, updateable: true, nillable: false, defaultedOnCreate: false }] }) : undefined));
    s.queries.push(['FROM Account WHERE Name IN', [{ Name: 'Example Ministry' }]]);
    const plan = tool(s.integration, 'salesforce_create').plan!({ object: 'Account', records: [{ Name: 'Example Ministry' }, { Name: "Children's Example Agency" }] }, ctx);
    expect(plan.warnings).toEqual(['An Account named “Example Ministry” already exists.']);
    expect(s.soql.some((q) => q.includes("'Children\\'s Example Agency'"))).toBe(true);
    expect(plan.targets).toHaveLength(2);
  });

  it('runs an approved create and links the new records by name', () => {
    const s = withDescribes();
    s.p.respond((r) => (r.url === `${BASE}/composite/sobjects` && r.method === 'post' ? json([{ id: OPP, success: true }]) : undefined));
    s.queries.push(['FROM Opportunity WHERE Id IN', [{ Id: OPP, Name: 'Example Ministry 2028' }]]);
    const out = tool(s.integration, 'salesforce_create').run({}, { title: '', rows: [], warnings: [], targets: [], payload: { object: 'Opportunity', records: [{ Name: 'Example Ministry 2028' }] } }, ctx);
    expect(out.summary).toBe('Created 1 Opportunity record');
    expect(out.links).toEqual([{ title: 'Example Ministry 2028', url: `https://inst.example.my.salesforce.com/${OPP}` }]);
    expect(JSON.parse(s.p.requests.find((r) => r.method === 'post')!.body!).records[0].attributes).toEqual({ type: 'Opportunity' });
  });

  it('turns ids in error messages into names', () => {
    const s = withDescribes();
    s.queries.push(['FROM Opportunity WHERE Id IN', [{ Id: OPP, Name: 'Example Ministry 2027' }]]);
    expect(() => tool(s.integration, 'salesforce_update').plan!({ object: 'Opportunity', updates: [{ id: OPP_OTHER, fields: { Name: 'a' } }] }, ctx)).toThrow(/^Opportunity a host visit was not found\.$/);
  });
});

describe('salesforce scope: what Bill may change', () => {
  const scope = (s: ReturnType<typeof setup>, program = PROGRAM) => new SalesforceScope(s.sf, program);
  const existing = (object: string, id: string) => ({ kind: 'existing' as const, system: 'salesforce', object, id });
  const fresh = (object: string, fields: Record<string, unknown>) => ({ kind: 'new' as const, system: 'salesforce', object, fields });

  it('allows host visits of the program and blocks those of another program', () => {
    const s = setup();
    s.queries.push([`CampaignId = '${PROGRAM}'`, [{ Id: OPP }]]);
    expect(scope(s).violations([existing('Opportunity', OPP)])).toEqual([]);
    expect(scope(s).violations([existing('Opportunity', OPP_OTHER)])).toEqual([`Opportunity ${OPP_OTHER} does not belong to the selected program`]);
  });

  it('allows the program and its child campaigns only', () => {
    const s = setup();
    s.queries.push(['FROM Campaign WHERE Id IN', [{ Id: PROGRAM, ParentId: null }, { Id: '701000000000003AAA', ParentId: PROGRAM }, { Id: OTHER, ParentId: '701000000000009AAA' }]]);
    expect(scope(s).violations([existing('Campaign', PROGRAM), existing('Campaign', '701000000000003AAA'), existing('Campaign', OTHER)]))
      .toEqual([`Campaign ${OTHER} does not belong to the selected program`]);
  });

  it('allows members and contacts linked to the program or its visits', () => {
    const s = setup();
    s.queries.push(['SELECT LeadId FROM CampaignMember', [{ LeadId: LEAD }]]);
    s.queries.push(['SELECT ContactId FROM CampaignMember', []]);
    s.queries.push(['SELECT ContactId FROM OpportunityContactRole', [{ ContactId: '003000000000001AAA' }]]);
    expect(scope(s).violations([existing('Lead', LEAD), existing('Lead', '00Q000000000002AAA'), existing('Contact', '003000000000001AAA'), existing('Contact', '003000000000002AAA')]))
      .toEqual(['Contact 003000000000002AAA does not belong to the selected program', 'Lead 00Q000000000002AAA does not belong to the selected program']);
  });

  it('treats existing accounts and unknown objects as read-only, but allows new accounts', () => {
    const s = setup();
    expect(scope(s).violations([existing('Account', '001000000000001AAA')])).toHaveLength(1);
    expect(scope(s).violations([fresh('Account', { Name: 'x' })])).toEqual([]);
    expect(scope(s).violations([fresh('Report', {})])).toEqual(['Report records are read-only for Bill']);
  });

  it('lets Bill create new members and contacts anywhere, but other new records only inside the program', () => {
    const s = setup();
    s.queries.push([`CampaignId = '${PROGRAM}'`, [{ Id: OPP }]]);
    const v = scope(s).violations([
      fresh('Lead', { LastName: 'Doe' }), fresh('Contact', { LastName: 'Doe' }),
      fresh('Opportunity', { CampaignId: PROGRAM }), fresh('Opportunity', { CampaignId: OTHER }), fresh('Opportunity', {}),
      fresh('CampaignMember', { CampaignId: PROGRAM, LeadId: LEAD }), fresh('CampaignMember', { CampaignId: OTHER, LeadId: LEAD }),
      fresh('Campaign', { ParentId: PROGRAM }), fresh('Campaign', {}),
    ]);
    expect(v).toEqual([
      'new Opportunity must have CampaignId = the selected program', 'new Opportunity must have CampaignId = the selected program',
      'new CampaignMember must have CampaignId = the selected program', 'a new Campaign must be a child of the selected program (ParentId)',
    ]);
  });

  it('checks the host visit of a new contact role and the links of a new task', () => {
    const s = setup();
    s.queries.push([`Id IN ('${OPP}') AND CampaignId = '${PROGRAM}'`, [{ Id: OPP }]]);
    s.queries.push(['FROM Campaign WHERE Id IN', [{ Id: PROGRAM }]]);
    expect(scope(s).violations([fresh('OpportunityContactRole', { OpportunityId: OPP, ContactId: '003000000000001AAA' })])).toEqual([]);
    expect(scope(s).violations([fresh('OpportunityContactRole', { OpportunityId: OPP_OTHER })])).toHaveLength(1);
    expect(scope(s).violations([fresh('Task', { WhatId: PROGRAM, Subject: 'Call host' })])).toEqual([]);
    expect(scope(s).violations([fresh('Task', { Subject: 'No link' })])[0]).toMatch(/must be linked/);
  });

  it('never lets Bill create or change the audit trail tasks', () => {
    const s = setup();
    s.queries.push(['FROM Campaign WHERE Id IN', [{ Id: PROGRAM }]]);
    s.queries.push(['FROM Task WHERE Id IN', [{ Id: '00T000000000001AAA', WhatId: PROGRAM, Subject: 'Bill · Prompt: Hello' }, { Id: '00T000000000002AAA', WhatId: PROGRAM, Subject: 'Send letters' }]]);
    expect(scope(s).violations([fresh('Task', { WhatId: PROGRAM, Subject: 'Bill · Answer' })])[0]).toMatch(/reserved for the audit trail/);
    expect(scope(s).violations([existing('Task', '00T000000000001AAA'), existing('Task', '00T000000000002AAA')]))
      .toEqual(['Task 00T000000000001AAA does not belong to the selected program']);
  });

  it('fails closed on invalid ids', () => {
    const s = setup();
    expect(scope(s).violations([existing('Opportunity', "006' OR '1'='1")])[0]).toMatch(/invalid id/);
    expect(scope(s, 'bogus').violations([fresh('Lead', {})])[0]).toMatch(/no valid id/);
    expect(s.soql).toEqual([]);
  });

  it('is applied through the integration, with names for the ids in the reasons', () => {
    const s = setup();
    s.queries.push(['FROM Opportunity WHERE Id IN (\'' + OPP_OTHER + '\') AND', []]);
    s.queries.push(['SELECT Id, Name FROM Opportunity', [{ Id: OPP_OTHER, Name: 'Example Ministry 2026' }]]);
    expect(s.integration.scopeViolations([existing('Opportunity', OPP_OTHER)], { programId: PROGRAM, programName: 'x' }))
      .toEqual(['Opportunity “Example Ministry 2026” does not belong to the selected program']);
  });
});
