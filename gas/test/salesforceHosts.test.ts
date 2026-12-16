import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../src/core/config';
import { Mapping } from '../src/core/mapping';
import { SF_PROP, SalesforceClient } from '../src/services/salesforce';
import {
  accountAddress, contacts, findPeopleByEmail, hostVisits, invitationLetters, letterAddressees, letterSigners, missingLetterFields,
  saveSignerDefaults, searchAccounts, setProgramLetterSigners, setProgramTopic, setProgramTopicDetails, sfDateTime, stageLabel, updateLetter, updateVisitTime,
} from '../src/services/salesforceHosts';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const config = { ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' };

const OPP_FIELDS = ['Id', 'Name', 'StageName', 'Visit_Start__c', 'Visit_End__c', 'Visit_Location__c', 'Invitation_Letter_Status__c', 'Invitation_Letter__c', 'Invitation_Letter_Addressee__c', 'Invitation_Letter_Checked__c', 'Invitation_Letter_Signing_Id__c'];

/** Describe answers and SOQL answers by substring of the decoded query. */
function setup(opts: { oppFields?: string[]; queries?: [string, unknown[]][] } = {}) {
  const p = fakePlatform();
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  const sf = new SalesforceClient(p, config, new Mapping());
  const describes: Record<string, string[]> = {
    Opportunity: opts.oppFields ?? OPP_FIELDS,
    Campaign: ['Id', 'Name', 'Study_Tour_Topic__c', 'Study_Tour_Topic_Details__c', 'Invitation_Letter_Signer_1__c', 'Invitation_Letter_Signer_2__c'],
    Contact: ['Id', 'VIP__c', 'Greeting__c'],
    User: ['Id', 'Name', 'Signature_Role__c', 'Sponsoring_Organization__c'],
  };
  p.respond((r) => {
    const m = r.url.match(/\/sobjects\/(\w+)\/describe$/);
    return m && describes[m[1]] ? json({ fields: describes[m[1]].map((name) => ({ name })) }) : undefined;
  });
  for (const [needle, rows] of opts.queries ?? []) {
    p.respond((r) => (r.url.includes('/query?q=') && decodeURIComponent(r.url).includes(needle) ? json({ records: rows }) : undefined));
  }
  return { p, sf };
}

const patches = (p: FakePlatform) => p.requests.filter((r) => r.method === 'patch');

describe('hostVisits', () => {
  const opp = {
    Id: '006000000000001AAA', Name: 'Example Embassy - Visit', StageName: 'Closed Won', AccountId: '001000000000001AAA',
    Account: { Name: 'Example Embassy', BillingStreet: 'Example Street 1\nBlock B', BillingPostalCode: '10117', BillingCity: 'Berlin', BillingCountry: 'Germany' },
    Visit_Start__c: '2027-05-12T09:30:00.000+0000', Visit_End__c: '2027-05-12T11:00:00.000+0000', List_Deadline__c: '2027-04-20',
    Attendee_List_Recipient__c: '003000000000009AAA', Attendee_List_Recipient__r: { Name: 'John Doe', Email: 'john.doe@example.com', Greeting__c: 'Dear Mr Doe:' },
    Visit_Location__c: null,
  };
  const second = { ...opp, Id: '006000000000002AAA', Name: 'Second', Visit_Start__c: null, Visit_End__c: null, Visit_Location__c: ' Own Street 5, Berlin ', Attendee_List_Recipient__r: null, Attendee_List_Recipient__c: null };

  it('reads visits with speakers, documents and the fallback address', () => {
    const { sf } = setup({
      queries: [
        ['FROM OpportunityContactRole', [
          { OpportunityId: opp.Id, Contact: { Name: 'Jane Doe', Title: 'Ambassador' } },
          { OpportunityId: opp.Id, Contact: { Name: 'Max Example', Title: '' } },
        ]],
        ['FROM ContentDocumentLink', [
          { LinkedEntityId: opp.Id, ContentDocumentId: '069A', ContentDocument: { LatestPublishedVersionId: '068A', Title: 'Host agenda', FileExtension: 'PDF', ContentModifiedDate: '2027-01-01T10:00:00.000+0000' } },
          { LinkedEntityId: opp.Id, ContentDocumentId: '069B', ContentDocument: { LatestPublishedVersionId: '068B', Title: 'Attendee form', FileExtension: 'xlsx' } },
        ]],
        ['FROM Opportunity WHERE CampaignId', [opp, second]],
      ],
    });
    const v = hostVisits(sf, '701000000000001AAA');
    expect(v).toHaveLength(2);
    expect(v[0]).toMatchObject({
      id: opp.Id, organization: 'Example Embassy', stage: 'Closed Won', visitStart: '2027-05-12T09:30:00.000Z', listDeadline: '2027-04-20',
      recipientName: 'John Doe', recipientGreeting: 'Dear Mr Doe:', location: 'Example Street 1, Block B, 10117 Berlin, Germany',
      speakers: ['Jane Doe, Ambassador', 'Max Example'],
    });
    expect(v[0].documents).toEqual([{ id: '068A', documentId: '069A', title: 'Host agenda', fileExtension: 'pdf', modified: '2027-01-01T10:00:00.000Z' }]);
    expect(v[1]).toMatchObject({ location: 'Own Street 5, Berlin', speakers: [], documents: [], visitStart: undefined, recipientName: '' });
  });

  it('skips the location field when the org lacks it, and the extras on request', () => {
    const { p, sf } = setup({ oppFields: ['Id'], queries: [['FROM Opportunity WHERE CampaignId', [opp]]] });
    const v = hostVisits(sf, '701000000000001AAA', { extras: false });
    expect(v[0].location).toBe('Example Street 1, Block B, 10117 Berlin, Germany');
    const q = p.requests.map((r) => decodeURIComponent(r.url)).filter((u) => u.includes('/query?q='));
    expect(q).toHaveLength(1);
    expect(q[0]).not.toContain('Visit_Location__c');
  });

  it('only lists contacts with the Official role as speakers', () => {
    const { p, sf } = setup({ queries: [['FROM OpportunityContactRole', []], ['FROM ContentDocumentLink', []], ['FROM Opportunity WHERE', [opp]]] });
    hostVisits(sf, '701000000000001AAA');
    expect(p.requests.map((r) => decodeURIComponent(r.url)).some((u) => u.includes("Role = 'Official'"))).toBe(true);
  });
});

describe('helpers', () => {
  it('parses Salesforce date-times', () => {
    expect(sfDateTime('2027-05-12T09:30:00.000+0000')).toBe('2027-05-12T09:30:00.000Z');
    expect(sfDateTime('2027-05-12T11:30:00+02:00')).toBe('2027-05-12T09:30:00.000Z');
    expect(sfDateTime(null)).toBeUndefined();
    expect(sfDateTime('nonsense')).toBeUndefined();
    expect(accountAddress({ BillingCity: 'Berlin' })).toBe('Berlin');
    expect(accountAddress(null)).toBe('');
  });

  it('labels stages from the mapping', () => {
    const { sf } = setup();
    expect(stageLabel(sf, 'Qualification')).toBe('Identified');
    expect(stageLabel(sf, 'Needs Analysis')).toBe('Letter sent');
    expect(stageLabel(sf, 'Negotiation')).toBe('In discussion');
    expect(stageLabel(sf, 'Closed Won')).toBe('Confirmed');
    expect(stageLabel(sf, 'Closed Lost')).toBe('Declined');
    expect(stageLabel(sf, 'Custom Stage')).toBe('Custom Stage');
  });
});

describe('writes', () => {
  it('writes the visit time and location', () => {
    const { p, sf } = setup();
    p.respond((r) => (r.method === 'patch' ? { status: 204, body: '' } : undefined));
    updateVisitTime(sf, '006000000000001AAA', '2027-05-12T09:30:00Z', '2027-05-12T11:00:00Z', ' Example Street 1 ');
    expect(JSON.parse(patches(p)[0].body!)).toEqual({
      Visit_Start__c: '2027-05-12T09:30:00.000Z', Visit_End__c: '2027-05-12T11:00:00.000Z', Visit_Location__c: 'Example Street 1',
    });
    expect(() => updateVisitTime(sf, '006000000000001AAA', 'x', 'y', '')).toThrow(/valid date/);
    expect(() => updateVisitTime(sf, '006000000000001AAA', '2027-05-12T11:00:00Z', '2027-05-12T09:00:00Z', '')).toThrow(/cannot end before/);
  });

  it('writes letter fields and skips fields the org lacks', () => {
    const { p, sf } = setup({ oppFields: ['Id', 'Invitation_Letter_Status__c'] });
    p.respond((r) => (r.method === 'patch' ? { status: 204, body: '' } : undefined));
    updateLetter(sf, '006000000000001AAA', { letterStatus: 'Draft', letterDocument: 'https://docs.example.com/x', letterSigningId: null });
    expect(JSON.parse(patches(p)[0].body!)).toEqual({ Invitation_Letter_Status__c: 'Draft' });
    updateLetter(sf, '006000000000001AAA', { letterDocument: 'x' });
    expect(patches(p)).toHaveLength(1);
  });

  it('saves program signers, topic and signer details', () => {
    const { p, sf } = setup();
    p.respond((r) => (r.method === 'patch' ? { status: 204, body: '' } : undefined));
    setProgramLetterSigners(sf, '701000000000001AAA', ['005000000000001AAA', '005000000000002AAA']);
    expect(JSON.parse(patches(p)[0].body!)).toEqual({ Invitation_Letter_Signer_1__c: '005000000000001AAA', Invitation_Letter_Signer_2__c: '005000000000002AAA' });
    expect(setProgramTopic(sf, '701000000000001AAA', '  Digital Democracy ')).toBe('Digital Democracy');
    expect(JSON.parse(patches(p)[1].body!)).toEqual({ Study_Tour_Topic__c: 'Digital Democracy' });
    saveSignerDefaults(sf, '005000000000001AAA', 'Executive Director', '');
    expect(JSON.parse(patches(p)[2].body!)).toEqual({ Signature_Role__c: 'Executive Director', Sponsoring_Organization__c: null });
  });

  it('saves the topic details and refuses too long ones', () => {
    const { p, sf } = setup();
    p.respond((r) => (r.method === 'patch' ? { status: 204, body: '' } : undefined));
    expect(setProgramTopicDetails(sf, '701000000000001AAA', ' Who pays? ')).toBe('Who pays?');
    expect(JSON.parse(patches(p)[0].body!)).toEqual({ Study_Tour_Topic_Details__c: 'Who pays?' });
    expect(() => setProgramTopicDetails(sf, '701000000000001AAA', 'x'.repeat(5001))).toThrow(/too long/);
  });

  it('says what to deploy when the fields are missing', () => {
    const { sf } = setup();
    (sf as any).mapping = new Mapping({ program: { topic: 'Missing__c' } });
    expect(() => setProgramTopic(sf, '701000000000001AAA', 'x')).toThrow(/not deployed/);
  });
});

describe('invitation letters', () => {
  it('lists missing fields', () => {
    expect(missingLetterFields(setup().sf)).toEqual([]);
    expect(missingLetterFields(setup({ oppFields: ['Id'] }).sf)).toEqual([
      'Opportunity.Invitation_Letter_Status__c', 'Opportunity.Invitation_Letter__c', 'Opportunity.Invitation_Letter_Addressee__c',
      'Opportunity.Invitation_Letter_Checked__c', 'Opportunity.Invitation_Letter_Signing_Id__c',
    ]);
  });

  it('reads the letter state per visit', () => {
    const { sf } = setup({
      queries: [['FROM Opportunity WHERE Id IN', [{
        Id: '006000000000001AAA', Invitation_Letter_Status__c: 'in review', Invitation_Letter__c: 'https://docs.google.com/document/d/DOC123456789/edit',
        Invitation_Letter_Addressee__c: '003000000000001AAA', Invitation_Letter_Checked__c: '2027-01-05T08:00:00.000+0000', Invitation_Letter_Signing_Id__c: null,
      }]]],
    });
    const r = invitationLetters(sf, ['006000000000001AAA', '006000000000002AAA']);
    expect(r['006000000000001AAA']).toEqual({
      status: 'inReview', documentUrl: 'https://docs.google.com/document/d/DOC123456789/edit', addresseeId: '003000000000001AAA',
      signingId: '', addresseeCheckedAt: '2027-01-05T08:00:00.000Z',
    });
    expect(invitationLetters(sf, [])).toEqual({});
  });

  it('reads the VIP contacts, primary first, without duplicates', () => {
    const c = { Name: 'Jane Doe', FirstName: 'Jane', LastName: 'Doe', Salutation: 'Ms.', Title: ' Ambassador ', Email: 'jane.doe@example.com', AccountId: '001000000000001AAA', Account: { Name: 'Example Embassy' }, LastModifiedDate: '2027-01-01T00:00:00.000+0000', Greeting__c: 'Dear Ambassador Doe:' };
    const { p, sf } = setup({
      queries: [['FROM OpportunityContactRole', [
        { OpportunityId: '006000000000001AAA', ContactId: '003000000000001AAA', IsPrimary: true, Contact: c },
        { OpportunityId: '006000000000001AAA', ContactId: '003000000000001AAA', IsPrimary: false, Contact: c },
      ]]],
    });
    const out = letterAddressees(sf, ['006000000000001AAA']);
    expect(out['006000000000001AAA']).toHaveLength(1);
    expect(out['006000000000001AAA'][0]).toMatchObject({ name: 'Jane Doe', title: 'Ambassador', greeting: 'Dear Ambassador Doe:', accountName: 'Example Embassy', isPrimary: true });
    expect(p.requests.map((r) => decodeURIComponent(r.url)).some((u) => u.includes('Contact.VIP__c = true'))).toBe(true);
  });

  it('returns no VIPs when the org has no VIP field', () => {
    const { sf } = setup();
    (sf as any).mapping = new Mapping({ contact: { vip: 'Missing__c' } });
    expect(letterAddressees(sf, ['006000000000001AAA'])).toEqual({});
  });

  it('reads the users who can sign', () => {
    const { sf } = setup({ queries: [['FROM User', [{ Id: '005000000000001AAA', Name: 'Jane Doe', Email: 'Jane.Doe@Example.com', Signature_Role__c: 'Director', Sponsoring_Organization__c: null }]]] });
    expect(letterSigners(sf)).toEqual([{ id: '005000000000001AAA', name: 'Jane Doe', email: 'jane.doe@example.com', role: 'Director', organization: '' }]);
  });
});

describe('accounts and contacts', () => {
  it('escapes the search text and maps the rows', () => {
    const { p, sf } = setup({ queries: [['FROM Account', [{ Id: '001000000000001AAA', Name: 'Example Embassy', Website: 'example.com' }]]] });
    expect(searchAccounts(sf, "50%_O'x")).toEqual([{ id: '001000000000001AAA', name: 'Example Embassy', website: 'example.com' }]);
    expect(decodeURIComponent(p.requests.at(-1)!.url)).toContain("LIKE '%50\\%\\_O\\'x%'");
    expect(searchAccounts(sf, '  ')).toEqual([]);
  });

  it('lists the contacts of an account and finds people by email', () => {
    const { sf } = setup({ queries: [
      ['FROM Contact WHERE AccountId', [{ Id: '003000000000001AAA', Name: 'Jane Doe', Email: 'jane.doe@example.com', Title: 'Ambassador' }]],
      ['FROM Contact WHERE Email', [{ Id: '003000000000001AAA', Name: 'Jane Doe', Email: 'jane.doe@example.com', Account: { Name: 'Example Embassy' } }]],
      ['FROM Lead', [{ Id: '00Q000000000001AAA', Name: 'Jane Doe', Email: 'jane.doe@example.com', Company: 'Example Co' }]],
    ] });
    expect(contacts(sf, '001000000000001AAA')[0]).toEqual({ id: '003000000000001AAA', name: 'Jane Doe', email: 'jane.doe@example.com', title: 'Ambassador' });
    expect(findPeopleByEmail(sf, 'Jane.Doe@example.com').map((x) => x.kind)).toEqual(['contact', 'lead']);
  });
});
