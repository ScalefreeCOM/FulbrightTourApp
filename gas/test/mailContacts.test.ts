import { describe, expect, it } from 'vitest';
import {
  applyExtraction, classify, collect, domainFromWebsite, domainsFromWebsite, extractionPrompt, isReadyAsLead, leadFields, mailQuery, normalizeName,
  organizationGuess, searchDomains, signatureExcerpt, splitName, suggestVisit, visitsWithoutContacts,
} from '../src/core/mailContacts';
import type { Candidate, ExistingRecord, Sighting, Visit } from '../src/core/mailContacts';

const day = (n: number): string => new Date(Date.UTC(2027, 0, 1) + n * 86400000).toISOString();
let counter = 0;
function mail(from: string, o: { to?: string; cc?: string; subject?: string; days?: number } = {}) {
  return { id: `id${++counter}`, from, to: o.to ?? '', cc: o.cc ?? '', subject: o.subject ?? 'Visit', date: day(o.days ?? 0) };
}

const court: Visit = { id: '006A', name: 'Court visit', organization: 'Example Court', accountId: '001A', declined: false, domains: ['court.example.lu'], contactIds: ['003X'] };
const ministry: Visit = { id: '006B', name: 'Ministry visit', organization: 'Example Ministry', accountId: '001B', declined: false, domains: ['ministry.example.lu'], contactIds: [] };
const declined: Visit = { id: '006C', name: 'Bank visit', organization: 'Example Bank', accountId: '001C', declined: true, domains: ['bank.example.com'], contactIds: [] };

function sighting(address: string, displayName: string, mails = 1): Sighting {
  return { address, displayName, mails, lastDate: day(0), lastSubject: 's' };
}

describe('collect', () => {
  it('counts addresses and skips the team, services and automated senders', () => {
    const mails = [
      mail('"Doe, Jane" <jane.doe@court.example.lu>', { to: 'me@fulbright.example.org', days: 1 }),
      mail('me@fulbright.example.org', { to: 'Jane Doe <jane.doe@court.example.lu>, John Roe <john.roe@ministry.example.lu>', cc: 'colleague@fulbright.example.org, calendar-notification@google.com', subject: 'Agenda', days: 3 }),
      mail('no-reply@ministry.example.lu', { to: 'me@fulbright.example.org' }),
    ];
    const s = collect(mails, ['me@fulbright.example.org'], ['fulbright.example.org']);
    expect(s.map((x) => x.address)).toEqual(['jane.doe@court.example.lu', 'john.roe@ministry.example.lu']);
    expect(s[0].mails).toBe(2);
    expect(s[0].lastSubject).toBe('Agenda');
    expect(s[0].displayName).toBe('Doe, Jane');
    expect(s[0].sentMessageId).toBe(mails[0].id);
    expect(s[1].sentMessageId).toBeUndefined();
  });
});

describe('classify', () => {
  const ref = (kind: ExistingRecord['kind'], id: string, email: string, accountId?: string): ExistingRecord =>
    ({ kind, id, name: 'Someone', email, accountId, accountName: accountId ? 'Example Ministry' : undefined });

  it('splits new and unlinked people and suggests host visits', () => {
    const sightings = [
      sighting('jane.doe@court.example.lu', 'Jane Doe', 3), sighting('john.roe@ministry.example.lu', 'ROE John'), sighting('max.muster@court.example.lu', 'Max Muster'),
      sighting('linked@court.example.lu', 'Linked'), sighting('member@gmail.com', 'A Member'), sighting('staff@fulbright.example.org', 'Staff', 9),
      sighting('info@other.example.net', '', 2), sighting('ignored@court.example.lu', 'Ig Nored', 5),
    ];
    const people: Record<string, ExistingRecord[]> = {
      'max.muster@court.example.lu': [ref('contact', '003M', 'max.muster@court.example.lu', '001B')],
      'linked@court.example.lu': [ref('contact', '003X', 'linked@court.example.lu', '001A')],
      'member@gmail.com': [ref('lead', '00QA', 'member@gmail.com')],
      'staff@fulbright.example.org': [ref('user', '005A', 'staff@fulbright.example.org')],
    };
    const r = classify(sightings, people, [court, ministry, declined], { ignored: ['ignored@court.example.lu'], skipLeadIds: ['00QA'] });
    expect(r.newPeople.map((c) => c.address)).toEqual(['jane.doe@court.example.lu', 'john.roe@ministry.example.lu', 'info@other.example.net']);
    const jane = r.newPeople[0];
    expect([jane.firstName, jane.lastName, jane.hostVisit, jane.organization]).toEqual(['Jane', 'Doe', 'Example Court', 'Example Court']);
    expect(jane.visitId).toBeUndefined();
    expect(jane.selected).toBe(true);
    const john = r.newPeople[1];
    expect([john.firstName, john.lastName, john.hostVisit]).toEqual(['John', 'Roe', 'Example Ministry']);
    const info = r.newPeople[2];
    expect(info.hostVisit).toBe('');
    expect(info.selected).toBe(false);
    expect(info.lastName).toBe('');
    // an existing contact not on any visit is suggested by its organisation, not by its mail domain
    expect(r.unlinked.map((c) => c.address)).toEqual(['max.muster@court.example.lu']);
    expect(r.unlinked[0].visitId).toBe('006B');
    expect(r.unlinked[0].reason).toBe('same organization');
    expect(visitsWithoutContacts(r).map((v) => v.id)).toEqual(['006B']);
  });

  it('relates leads that are no participants', () => {
    const sightings = ['official@ministry.example.lu', 'member@ministry.example.lu', 'done@ministry.example.lu'].map((a) => sighting(a, 'X Y'));
    const lead = (id: string, email: string): ExistingRecord => ({ kind: 'lead', id, name: 'Someone', email, accountName: 'Example Ministry' });
    const people = {
      'official@ministry.example.lu': [lead('00QA', 'official@ministry.example.lu')],
      'member@ministry.example.lu': [lead('00QB', 'member@ministry.example.lu')],
      'done@ministry.example.lu': [lead('00QC', 'done@ministry.example.lu')],
    };
    const r = classify(sightings, people, [court, ministry], { skipLeadIds: ['00QB', '00QC'] });
    expect(r.newPeople).toEqual([]);
    expect(r.unlinked.map((c) => c.address)).toEqual(['official@ministry.example.lu']);
    expect(r.unlinked[0].existing?.kind).toBe('lead');
    expect(r.unlinked[0].visitId).toBe('006B');
    expect(r.unlinked[0].organization).toBe('Example Ministry');
  });

  it('needs a unique match to suggest a visit', () => {
    const a: Visit = { id: '1', name: 'A', organization: 'A', accountId: 'x', declined: false, domains: ['example.eu'], contactIds: [] };
    const b: Visit = { id: '2', name: 'B', organization: 'B', accountId: 'y', declined: false, domains: ['example.eu'], contactIds: [] };
    expect(suggestVisit('p@example.eu', undefined, [a, b])).toBeUndefined();
    expect(suggestVisit('p@sub.court.example.lu', undefined, [court, ministry])?.visit.id).toBe('006A');
    expect(suggestVisit('p@bank.example.com', undefined, [court, declined])?.visit.id).toBe('006C');
    expect(suggestVisit('p@gmail.com', undefined, [court])).toBeUndefined();
  });
});

describe('names, domains and the query', () => {
  it('splits names', () => {
    expect(splitName('Doe, Jane', 'x@y.z').first).toBe('Jane');
    expect(splitName('DOE Jane Mary', 'x@y.z')).toEqual({ first: 'Jane Mary', last: 'Doe' });
    expect(splitName('Jane van Doe (Court)', 'x@y.z').last).toBe('Doe');
    expect(splitName('', 'jane.doe@example.com')).toEqual({ first: 'Jane', last: 'Doe' });
    expect(splitName('info@example.com', 'info@example.com').last).toBe('');
    expect(splitName('Prince', 'x@y.z')).toEqual({ first: '', last: 'Prince' });
  });

  it('normalizes capitalisation but keeps mixed case', () => {
    expect(normalizeName('MÜLLER-LUDENSCHEID')).toBe('Müller-Ludenscheid');
    expect(normalizeName('anna VON stein'.toUpperCase())).toBe('Anna von Stein');
    expect(normalizeName('McDonald')).toBe('McDonald');
    expect(normalizeName("o'brien")).toBe("O'Brien");
  });

  it('domains of websites', () => {
    expect(domainFromWebsite('https://www.court.example.lu/en/about')).toBe('court.example.lu');
    expect(domainFromWebsite('court.example.lu')).toBe('court.example.lu');
    expect(domainFromWebsite('')).toBeNull();
    expect(domainsFromWebsite('https://visiting.europarl.example.eu/en/x')).toEqual(['visiting.europarl.example.eu', 'europarl.example.eu']);
    expect(domainsFromWebsite('https://ec.example.eu/eurostat')).toEqual(['ec.example.eu']);
    expect(organizationGuess('example-court.lu')).toBe('Example-court');
    expect(organizationGuess('gmail.com')).toBe('');
  });

  it('builds the Gmail query from domains, city and program inside the time window', () => {
    const q = mailQuery({ name: 'Luxembourg', campaignName: '2027.04 Luxembourg Study Tour', city: 'Luxembourg', start: '2027-04-10', end: '2027-04-15' }, [court, ministry]);
    expect(q.startsWith('after:2026/06/10 before:2027/07/15')).toBe(true);
    expect(q).toContain('{court.example.lu ministry.example.lu "Luxembourg" "2027.04 Luxembourg Study Tour"}');
    expect(q.endsWith('-in:chats')).toBe(true);
  });

  it('search domains drop sub-domains and private services', () => {
    expect(searchDomains(['visiting.europarl.example.eu', 'europarl.example.eu', 'gmail.com', 'Court.example.lu', ''])).toEqual(['court.example.lu', 'europarl.example.eu']);
  });
});

describe('AI details', () => {
  const row = (address: string, displayName: string): Candidate => ({
    address, displayName, mails: 2, lastDate: day(0), lastSubject: 'Visit', firstName: '', lastName: '', title: '', organization: '', reason: '', selected: false, hostVisit: '', isFunctionAddress: false,
  });

  it('fills the rows from the answer', () => {
    const rows = [row('jane.doe@court.example.lu', 'jdoe'), row('info@court.example.lu', '')];
    const answer = { people: [
      { email: 'Jane.Doe@court.example.lu', firstName: 'jane', lastName: 'DOE', company: 'Example Court of Justice', jobTitle: 'Head of Protocol', isPerson: true },
      { email: 'info@court.example.lu', firstName: '', lastName: '', company: 'Example Court of Justice', isPerson: false },
    ] };
    expect(applyExtraction(answer, rows)).toBe(2);
    expect([rows[0].firstName, rows[0].lastName, rows[0].organization, rows[0].title]).toEqual(['Jane', 'Doe', 'Example Court of Justice', 'Head of Protocol']);
    expect(rows[0].selected).toBe(true);
    expect(rows[1].isFunctionAddress).toBe(true);
    expect(rows[1].selected).toBe(false);
    expect(applyExtraction('not json', rows)).toBe(0);
  });

  it('the prompt carries the signature and the host hint', () => {
    const c = { ...row('jane.doe@court.example.lu', 'Jane Doe'), hostVisit: 'Example Court', organization: 'Example Court' };
    const p = extractionPrompt([c], { [c.address]: 'Jane Doe\nHead of Protocol' }, { name: 'x', campaignName: '2027.04 Luxembourg Study Tour', city: 'Luxembourg', start: '', end: '' });
    expect(p.prompt).toContain('Head of Protocol');
    expect(p.prompt).toContain('host organization: Example Court');
    expect(p.system).toContain('2027.04 Luxembourg Study Tour');
  });

  it('the signature excerpt is the end of the own text only', () => {
    const body = 'Hello\n\nBest\nJane Doe\nHead of Protocol\n\nOn Mon, Max wrote:\n> old';
    expect(signatureExcerpt(body)).toContain('Head of Protocol');
    expect(signatureExcerpt(body)).not.toContain('old');
    expect(signatureExcerpt('x'.repeat(2000)).length).toBe(900);
  });
});

describe('lead fields', () => {
  const c: Candidate = {
    address: 'jane.doe@court.example.lu', displayName: 'Jane Doe', mails: 3, lastDate: day(0), lastSubject: 'Agenda', firstName: 'Jane', lastName: 'Doe', title: 'Head of Protocol',
    organization: 'Example Court', reason: '', selected: true, hostVisit: 'Example Court', isFunctionAddress: false,
  };
  it('builds the lead with the mapped greeting and lead source', () => {
    const f = leadFields(c, { tourName: '2027.04 Luxembourg Study Tour', greetingField: 'Greeting__c', leadSource: { field: 'LeadSource', value: 'Other' } });
    expect(f).toMatchObject({ LastName: 'Doe', Company: 'Example Court', Title: 'Head of Protocol', Website: 'court.example.lu', LeadSource: 'Other', Greeting__c: 'Dear Jane:' });
    expect(f.Description).toContain('Host visit: Example Court');
    expect(f).not.toHaveProperty('CampaignId');
  });

  it('keeps only the fields the org allows', () => {
    const g = leadFields(c, { tourName: 'T', greetingField: 'Greeting__c', allowed: new Set(['FirstName', 'LastName', 'Email', 'Company', 'Title']) });
    expect(Object.keys(g).sort()).toEqual(['Company', 'Email', 'FirstName', 'LastName', 'Title']);
  });

  it('ready as lead needs a last name, a company and a work address', () => {
    expect(isReadyAsLead(c)).toBe(true);
    expect(isReadyAsLead({ ...c, address: 'jane@gmail.com' })).toBe(false);
    expect(isReadyAsLead({ ...c, organization: '' })).toBe(false);
    expect(isReadyAsLead({ ...c, isFunctionAddress: true })).toBe(false);
  });
});
