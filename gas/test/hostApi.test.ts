import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { createCtx } from '../src/server/registry';
import { hostApi } from '../src/server/hostApi';
import { handlers } from '../src/server/handlers';
import { signatureTag } from '../src/core/invitationLetter';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const VISIT = '006000000000001AAA';
const CONTACT = '003000000000001AAA';
const USER1 = '005000000000001AAA';
const USER2 = '005000000000002AAA';
const TEMPLATE = 'TEMPLATE1234567';
const COPY = 'COPY123456789';

const DESCRIBE: Record<string, string[]> = {
  Opportunity: ['Id', 'Visit_Start__c', 'Visit_End__c', 'Visit_Location__c', 'Invitation_Letter_Status__c', 'Invitation_Letter__c', 'Invitation_Letter_Addressee__c', 'Invitation_Letter_Checked__c', 'Invitation_Letter_Signing_Id__c'],
  Campaign: ['Id', 'Study_Tour_City__c', 'Study_Tour_Topic__c', 'Drive_Folder__c', 'Invitation_Letter_Signer_1__c', 'Invitation_Letter_Signer_2__c'],
  Contact: ['Id', 'VIP__c', 'Greeting__c'],
  User: ['Id', 'Signature_Role__c', 'Sponsoring_Organization__c'],
};

interface Opts { topic?: string; sample?: string; ai?: boolean; template?: boolean; title?: string; city?: string; greeting?: string; configSigners?: boolean }

function setup(o: Opts = {}) {
  const p = fakePlatform({ now: new Date('2027-02-01T10:00:00Z') });
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({
    salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY',
    invitationLetterTemplateId: o.template === false ? '' : TEMPLATE,
    invitationLetterSigners: o.configSigners === false ? [] : ['jane.doe@example.com', 'john.doe@example.com'],
  }));
  if (o.sample !== '') p.scriptProps.set(PROP.letterSampleText, o.sample ?? 'We would be delighted to welcome {{tour}} to {{organization}}.\n\n{{body}}');
  if (o.ai !== false) p.userProps.set('key.gemini', 'TEST-KEY');

  // Salesforce state
  const opp: Record<string, any> = {
    Id: VISIT, Name: 'Example Embassy - Visit', StageName: 'Qualification', AccountId: '001000000000001AAA', CampaignId: PROGRAM,
    Account: { Name: 'Example Embassy', BillingStreet: 'Example Street 1', BillingPostalCode: '10117', BillingCity: 'Berlin', BillingCountry: 'Germany' },
    Visit_Start__c: '2027-05-12T09:30:00.000+0000', Visit_End__c: '2027-05-12T11:00:00.000+0000',
  };
  const campaign: Record<string, any> = {
    Id: PROGRAM, Name: 'Study Tour Berlin 2027', StartDate: '2027-05-10', EndDate: '2027-05-14', Study_Tour_City__c: o.city ?? 'Berlin',
    Study_Tour_Topic__c: o.topic ?? 'Digital Democracy', Drive_Folder__c: 'https://drive.google.com/drive/folders/TOURFOLDER12345',
    Invitation_Letter_Signer_1__c: null, Invitation_Letter_Signer_2__c: null,
  };
  const vip = {
    OpportunityId: VISIT, ContactId: CONTACT, IsPrimary: true,
    Contact: { Name: 'Jane Doe', FirstName: 'Jane', LastName: 'Doe', Salutation: 'Ms.', Title: o.title ?? 'Ambassador', Email: 'jane.doe@example.com', AccountId: '001000000000001AAA', Account: { Name: 'Example Embassy' }, LastModifiedDate: '2027-01-15T10:00:00.000+0000', Greeting__c: o.greeting ?? 'Dear Ambassador Doe:' },
  };
  const users = [
    { Id: USER1, Name: 'Jane Doe', Email: 'jane.doe@example.com', Signature_Role__c: 'Executive Director', Sponsoring_Organization__c: 'Example Commission' },
    { Id: USER2, Name: 'John Doe', Email: 'john.doe@example.com', Signature_Role__c: 'Program Manager', Sponsoring_Organization__c: 'Example Foundation' },
  ];
  const state = { opp, campaign, patches: [] as { url: string; body: any }[] };

  p.respond((r) => {
    const m = r.url.match(/\/sobjects\/(\w+)\/describe$/);
    return m && DESCRIBE[m[1]] ? json({ fields: DESCRIBE[m[1]].map((name) => ({ name })) }) : undefined;
  });
  p.respond((r) => {
    if (r.method !== 'patch') return undefined;
    const body = JSON.parse(r.body!);
    state.patches.push({ url: r.url, body });
    if (r.url.endsWith(`/sobjects/Opportunity/${VISIT}`)) Object.assign(opp, body);
    if (r.url.endsWith(`/sobjects/Campaign/${PROGRAM}`)) Object.assign(campaign, body);
    return { status: 204, body: '' };
  });
  const q = (needle: string, rows: () => unknown[]) => p.respond((r) => (r.url.includes('/query?q=') && decodeURIComponent(r.url).includes(needle) ? json({ records: rows() }) : undefined));
  q('Contact.VIP__c = true', () => [vip]);
  q("Role = 'Official'", () => []);
  q('FROM ContentDocumentLink', () => []);
  q('FROM Opportunity WHERE Id IN', () => [opp]);
  q('SELECT Id, CampaignId FROM Opportunity', () => [opp]);
  q('FROM Opportunity WHERE CampaignId', () => [opp]);
  q('FROM Campaign WHERE Id', () => [campaign]);
  q('FROM Account WHERE Id', () => [opp.Account]);
  q('FROM User', () => users);

  // Google
  let docText = 'Dear {{greeting}}\n{{body}}\n{{recipient_name}}';
  p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${TEMPLATE}` ? json({ body: { content: [{ paragraph: { elements: [{ startIndex: 1, textRun: { content: docText } }] } }] } }) : undefined));
  p.respond((r) => (r.url.includes('/drive/v3/files?') && r.method === 'get' ? json({ files: [] }) : undefined));
  p.respond((r) => (r.url.includes('/drive/v3/files?') && r.method === 'post' ? json({ id: 'FOLDER1234567' }) : undefined));
  p.respond((r) => (r.url.includes(`/files/${TEMPLATE}/copy`) ? json({ id: COPY }) : undefined));
  p.respond((r) => (r.url.endsWith(`/documents/${COPY}:batchUpdate`) ? json({ replies: [] }) : undefined));
  p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${COPY}` ? json({ body: { content: [{ paragraph: { elements: [{ startIndex: 1, textRun: { content: `Dear Ambassador Doe: ${signatureTag(0)}` } }] } }] } }) : undefined));
  p.respond((r) => (r.url.includes(`/files/${COPY}/comments`) ? json({ comments: [{ content: 'Please shorten', author: { displayName: 'Jane Doe' } }] }) : undefined));
  // AI (Gemini)
  p.respond((r) => {
    if (!r.url.includes('generativelanguage.googleapis.com') || !r.body!.includes('google_search')) return undefined;
    const research = r.body!.includes('We prepare an official letter');
    return json({ candidates: [{
      content: { parts: [{ text: research ? aiAnswer.research : aiAnswer.text }] },
      groundingMetadata: { groundingChunks: aiAnswer.sources.map((uri) => ({ web: { uri, title: 'example.com' } })) },
    }] });
  });
  p.respond((r) => (r.url === 'https://example.com/speech' ? { status: 200, body: '<p>Ambassador <b>Doe</b>: “Investment is how Europe&#8217;s promise reaches every region.”</p>' } : undefined));
  p.respond((r) => (r.url.includes('generativelanguage.googleapis.com') ? json({ candidates: [{ content: { parts: [{ text: aiAnswer.text }] } }] }) : undefined));

  return { p, ctx: createCtx(p), state, setDocText: (t: string) => { docText = t; } };
}

const aiAnswer = { sources: ['https://example.com/speech'], research: '{"facts": [{"text": "The embassy runs an investment program."}], "quotes": []}', text: '{"body": "We would be most grateful if you would receive {{tour}}."}' };
const call = (name: string, ctx: ReturnType<typeof createCtx>, args: unknown = {}): any => hostApi[name](ctx, args);
const sfPatches = (s: { patches: { url: string; body: any }[] }, object: string) => s.patches.filter((x) => x.url.includes(`/sobjects/${object}/`));
const lastGemini = (p: FakePlatform) => JSON.parse(p.requests.filter((r) => r.url.includes('generativelanguage') && !r.body!.includes('We prepare an official letter'))[0].body!).contents[0].parts[0].text as string;

describe('handler registry', () => {
  it('registers the host handlers without clashes', () => {
    for (const n of ['listHostVisits', 'updateVisitTime', 'letterOverview', 'checkAddressee', 'confirmAddressee', 'saveLetterSigners', 'saveSignerDetails', 'saveProgramTopic', 'createLetter', 'listSigners']) {
      expect(handlers[n], n).toBeTypeOf('function');
    }
  });
});

describe('host visits', () => {
  it('lists the visits with stage label, address and declined flag', () => {
    const { ctx } = setup();
    const rows = call('listHostVisits', ctx, { programId: PROGRAM });
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ id: VISIT, stageLabel: 'Identified', declined: false, location: 'Example Street 1, 10117 Berlin, Germany', visitStart: '2027-05-12T09:30:00.000Z' });
  });

  it('rejects an invalid program id and writes the visit time', () => {
    const { ctx, state } = setup();
    expect(() => call('listHostVisits', ctx, { programId: "x'; DROP" })).toThrow(/programId/);
    expect(call('updateVisitTime', ctx, { visitId: VISIT, start: '2027-05-12T10:00:00Z', end: '2027-05-12T11:30:00Z', location: 'Example Street 2' })).toEqual({ updated: true });
    expect(sfPatches(state, 'Opportunity')[0].body).toMatchObject({ Visit_Start__c: '2027-05-12T10:00:00.000Z', Visit_Location__c: 'Example Street 2' });
  });
});

describe('letter overview', () => {
  it('proposes the addressee with flags and the configured default signers', () => {
    const { ctx } = setup({ title: 'Former Ambassador' });
    const o = call('letterOverview', ctx, { programId: PROGRAM });
    expect(o).toMatchObject({ topic: 'Digital Democracy', signersSaved: false, missingFields: [], templateConfigured: true, folderConfigured: true, aiConfigured: true });
    expect(o.signers.map((s: any) => s.id)).toEqual([USER1, USER2]);
    expect(o.signers[0]).toMatchObject({ role: 'Executive Director', organization: 'Example Commission' });
    const item = o.items[0];
    expect(item).toMatchObject({ visitId: VISIT, status: 'none', confirmed: false, documentUrl: '' });
    expect(item.addressee.name).toBe('Jane Doe');
    expect(item.concerns.map((c: any) => c.kind)).toEqual(['formerTitle']);
  });

  it('uses the signers saved on the program and lists the users', () => {
    const { ctx, state } = setup({ configSigners: false });
    expect(call('letterOverview', ctx, { programId: PROGRAM }).signers).toEqual([]);
    const saved = call('saveLetterSigners', ctx, { programId: PROGRAM, signer1Id: USER2, signer2Id: USER1 });
    expect(saved.saved).toBe(true);
    expect(saved.signers.map((s: any) => s.id)).toEqual([USER2, USER1]);
    expect(sfPatches(state, 'Campaign')[0].body).toEqual({ Invitation_Letter_Signer_1__c: USER2, Invitation_Letter_Signer_2__c: USER1 });
    expect(call('listSigners', ctx, { programId: PROGRAM }).users).toHaveLength(2);
    expect(() => call('saveLetterSigners', ctx, { programId: PROGRAM, signer1Id: USER1, signer2Id: USER1 })).toThrow(/two different/);
  });

  it('saves the topic and signer details', () => {
    const { ctx, state } = setup();
    expect(call('saveProgramTopic', ctx, { programId: PROGRAM, topic: ' European Sovereignty ' })).toEqual({ topic: 'European Sovereignty' });
    expect(call('saveSignerDetails', ctx, { userId: USER1, role: 'Director', organization: 'Example Commission' })).toEqual({ saved: true });
    expect(sfPatches(state, 'User')[0].body).toEqual({ Signature_Role__c: 'Director', Sponsoring_Organization__c: 'Example Commission' });
  });
});

describe('addressee check', () => {
  it('searches the web and gives the sources', () => {
    const { ctx, p } = setup();
    aiAnswer.text = '{"status": "former", "explanation": "Left in 2026.", "current_holder": "John Doe"}';
    const r = call('checkAddressee', ctx, { visitId: VISIT });
    expect(r).toMatchObject({ contactId: CONTACT, status: 'former', isCurrent: false, currentHolder: 'John Doe', provider: 'Gemini' });
    expect(r.note).toMatch(/Open the sources/);
    expect(r.sources).toEqual([{ title: 'example.com', url: 'https://example.com/speech' }]);
    expect(JSON.parse(p.requests.find((x) => x.url.includes('generativelanguage'))!.body!).tools).toEqual([{ google_search: {} }]);
    expect(lastGemini(p)).toContain('Today is 2027-02-01');
    aiAnswer.text = 'no idea';
    expect(() => call('checkAddressee', ctx, { visitId: VISIT })).toThrow(/no usable answer/);
  });

  it('needs an AI key', () => {
    const { ctx } = setup({ ai: false });
    expect(() => call('checkAddressee', ctx, { visitId: VISIT })).toThrow(/No AI key/);
  });

  it('stores who and when on the visit', () => {
    const { ctx, state } = setup();
    const item = call('confirmAddressee', ctx, { visitId: VISIT });
    expect(sfPatches(state, 'Opportunity')[0].body).toEqual({ Invitation_Letter_Addressee__c: CONTACT, Invitation_Letter_Checked__c: '2027-02-01T10:00:00.000Z' });
    expect(item).toMatchObject({ confirmed: true, checkedAt: '2027-02-01T10:00:00.000Z' });
    expect(() => call('confirmAddressee', ctx, { visitId: VISIT, contactId: '003000000000999AAA' })).toThrow(/not a VIP/);
  });
});

describe('greeting and city', () => {
  it('flags a first-name greeting, suggests a better one and saves it on the contact', () => {
    const { ctx, state } = setup({ greeting: 'Dear Jane:' });
    expect(call('letterOverview', ctx, { programId: PROGRAM }).items[0].concerns.map((c: any) => c.kind)).toEqual(['greeting']);
    aiAnswer.text = '{"greeting": "Dear Ambassador Doe:", "explanation": "Office and last name."}';
    expect(call('suggestGreeting', ctx, { visitId: VISIT })).toEqual({ contactId: CONTACT, greeting: 'Dear Ambassador Doe:', explanation: 'Office and last name.' });
    expect(sfPatches(state, 'Contact')).toHaveLength(0);
    aiAnswer.text = '{"greeting": "Hi Jane,"}';
    expect(call('suggestGreeting', ctx, { visitId: VISIT }).greeting).toBe('Dear Ms. Doe:');
    expect(call('saveGreeting', ctx, { visitId: VISIT, contactId: CONTACT, greeting: ' Dear Ambassador Doe: ' })).toEqual({ saved: true });
    expect(sfPatches(state, 'Contact')[0].body).toEqual({ Greeting__c: 'Dear Ambassador Doe:' });
    expect(() => call('saveGreeting', ctx, { visitId: VISIT, contactId: '003000000000999AAA', greeting: 'x' })).toThrow(/not a VIP/);
  });

  it('checks the facts of the created letter', () => {
    const { ctx, p, state } = setup();
    expect(() => call('checkLetterFacts', ctx, { visitId: VISIT })).toThrow();
    state.opp.Invitation_Letter_Status__c = 'Draft'; state.opp.Invitation_Letter__c = `https://docs.google.com/document/d/${COPY}/edit`;
    aiAnswer.text = '{"claims": [{"text": "Dear Ambassador Doe", "verdict": "wrong", "basis": "web", "note": "Left in 2026.", "url": "https://example.com/speech"}]}';
    const before = state.patches.length;
    const r = call('checkLetterFacts', ctx, { visitId: VISIT });
    expect(r.claims.map((c: any) => [c.verdict, c.text])).toEqual([['wrong', ''], ['wrong', 'Dear Ambassador Doe']]);
    expect(r.claims[0].note).toContain('10–14 May 2027');
    expect(r.incomplete).toBe('');
    expect(p.requests.filter((x) => x.url.includes('generativelanguage')).at(-1)!.body).toContain('Dear Ambassador Doe: [signature');
    expect(state.patches.length).toBe(before);
    aiAnswer.text = 'no idea';
    expect(call('checkLetterFacts', ctx, { visitId: VISIT }).incomplete).toMatch(/Only the dates/);
  });

  it('creates no letter while the program dates are in the past', () => {
    const { ctx, state } = setup();
    expect(call('letterOverview', ctx, { programId: PROGRAM }).dateProblem).toBeNull();
    call('confirmAddressee', ctx, { visitId: VISIT });
    state.campaign.StartDate = '2027-01-14'; state.campaign.EndDate = '2027-01-14';
    expect(call('letterOverview', ctx, { programId: PROGRAM }).dateProblem).toMatchObject({ blocking: true });
    expect(() => call('createLetter', ctx, { visitId: VISIT })).toThrow(/14 January 2027, which is not in the future.*12 May 2027/);
  });

  it('creates no letter without a city or greeting', () => {
    const a = setup({ city: '' });
    expect(call('letterOverview', a.ctx, { programId: PROGRAM }).cityProblem).toMatchObject({ suggestion: 'Berlin', blocking: true });
    call('confirmAddressee', a.ctx, { visitId: VISIT });
    expect(() => call('createLetter', a.ctx, { visitId: VISIT })).toThrow(/no city/);
    call('saveProgramCity', a.ctx, { programId: PROGRAM, city: ' Berlin ' });
    expect(call('letterOverview', a.ctx, { programId: PROGRAM }).cityProblem).toBeNull();
    const b = setup({ greeting: '' });
    call('confirmAddressee', b.ctx, { visitId: VISIT });
    expect(() => call('createLetter', b.ctx, { visitId: VISIT })).toThrow(/no greeting/);
    expect(call('letterOverview', setup({ city: 'Paris' }).ctx, { programId: PROGRAM }).cityProblem).toMatchObject({ blocking: false });
  });
});

describe('createLetter', () => {
  it('needs a confirmed addressee', () => {
    const { ctx } = setup();
    expect(() => call('createLetter', ctx, { visitId: VISIT })).toThrow(/Confirm the addressee/);
  });

  it('needs the topic, the template and the tour folder', () => {
    const a = setup({ topic: ' ' });
    call('confirmAddressee', a.ctx, { visitId: VISIT });
    // the whitespace-only topic is trimmed away by the program loader's consumer
    expect(() => call('createLetter', a.ctx, { visitId: VISIT })).toThrow(/topic/);
    const b = setup({ template: false });
    call('confirmAddressee', b.ctx, { visitId: VISIT });
    expect(() => call('createLetter', b.ctx, { visitId: VISIT })).toThrow(/template/);
  });

  it('needs {{body}} in the template when there is a sample text', () => {
    const a = setup();
    a.setDocText('Dear {{greeting}}');
    call('confirmAddressee', a.ctx, { visitId: VISIT });
    expect(() => call('createLetter', a.ctx, { visitId: VISIT })).toThrow(/\{\{body\}\}/);
  });

  it('creates the letter, adapts the text with the AI, saves the signers and writes status and link; a second call returns the same letter', () => {
    const { ctx, p, state } = setup();
    aiAnswer.text = '{"body": "We would be most grateful if you would receive {{tour}}."}';
    call('confirmAddressee', ctx, { visitId: VISIT });
    const r = call('createLetter', ctx, { visitId: VISIT, notes: 'Mention the panel' });
    expect(r).toMatchObject({ created: true, documentUrl: `https://docs.google.com/document/d/${COPY}/edit`, warning: '', unfilled: [] });
    expect(r.item).toMatchObject({ status: 'draft', documentUrl: r.documentUrl });

    const prompt = lastGemini(p);
    expect(prompt).toContain('topic: Digital Democracy');
    expect(prompt).toContain('Mention the panel');
    expect(prompt).toContain('recipient_name: Jane Doe');
    expect(prompt).not.toContain('jane.doe@example.com');

    const fill = p.requests.filter((x) => x.url.endsWith(':batchUpdate')).map((x) => JSON.parse(x.body!).requests as any[])[0];
    const byText = Object.fromEntries(fill.filter((x) => x.replaceAllText).map((x) => [x.replaceAllText.containsText.text, x.replaceAllText.replaceText]));
    expect(byText['{{body}}']).toBe('We would be most grateful if you would receive {{tour}}.');
    expect(byText['{{recipient_name}}']).toBe('Jane Doe');
    expect(byText['{{visit_date}}']).toBe('12 May 2027');
    expect(byText['{{visit_time}}']).toBe('11:30–13:00'); // Europe/Brussels
    expect(byText['{{address}}']).toBe('Example Street 1\n10117 Berlin\nGermany');
    expect(byText['{{signer1_role}}']).toBe('Executive Director');

    const copy = p.requests.find((x) => x.url.includes('/copy'))!;
    expect(JSON.parse(copy.body!)).toEqual({ name: 'Letter to Ambassador Doe', parents: ['FOLDER1234567'] });
    expect(sfPatches(state, 'Opportunity').at(-1)!.body).toEqual({ Invitation_Letter_Status__c: 'Draft', Invitation_Letter__c: r.documentUrl, Invitation_Letter_Signing_Id__c: null });
    expect(sfPatches(state, 'Campaign')[0].body).toEqual({ Invitation_Letter_Signer_1__c: USER1, Invitation_Letter_Signer_2__c: USER2 });

    const before = p.requests.length;
    const again = call('createLetter', ctx, { visitId: VISIT });
    expect(again).toMatchObject({ created: false, documentUrl: r.documentUrl });
    expect(p.requests.slice(before).some((x) => x.url.includes('/copy'))).toBe(false);
    expect(call('createLetter', ctx, { visitId: VISIT, recreate: true }).created).toBe(true);
  });

  it('uses a quote only if its exact words are on the page, and notes the source in the Doc', () => {
    const real = 'Investment is how Europe’s promise reaches every region.', invented = 'Investment is the beating heart of our Union.';
    const { ctx, p } = setup();
    call('confirmAddressee', ctx, { visitId: VISIT });
    const before = { ...aiAnswer };
    const quote = (text: string) => ({ text, speaker: 'Jane Doe', occasion: 'Speech, 2026', url: 'https://example.com/speech' });
    aiAnswer.research = JSON.stringify({ facts: [{ text: 'The embassy runs an investment program.' }], quotes: [quote(real), quote(invented)] });
    aiAnswer.text = JSON.stringify({ body: `As you said, “${real}”` });
    const r = call('createLetter', ctx, { visitId: VISIT });
    expect(r.research).toMatchObject({ unconfirmed: 1, quotes: [{ text: real }] });
    expect(r.warning).toBe('');
    expect(lastGemini(p)).toContain('The embassy runs an investment program.');
    expect(lastGemini(p)).toContain(real);
    expect(lastGemini(p)).not.toContain(invented);
    const comment = p.requests.find((x) => x.method === 'post' && x.url.includes(`/files/${COPY}/comments`))!;
    expect(JSON.parse(comment.body!).content).toContain('https://example.com/speech');
    aiAnswer.text = JSON.stringify({ body: `As you said, “${invented}”` });
    expect(call('createLetter', ctx, { visitId: VISIT, recreate: true }).warning).toMatch(/without a confirmed source/);
    Object.assign(aiAnswer, before);
  });

  it('falls back to the sample text and says so when the AI fails', () => {
    const { ctx, p } = setup();
    aiAnswer.text = 'garbage';
    call('confirmAddressee', ctx, { visitId: VISIT });
    const r = call('createLetter', ctx, { visitId: VISIT });
    expect(r.created).toBe(true);
    expect(r.warning).toMatch(/sample text is used/);
    const fill = p.requests.filter((x) => x.url.endsWith(':batchUpdate')).map((x) => JSON.parse(x.body!).requests as any[])[0];
    expect(fill.find((x) => x.replaceAllText?.containsText.text === '{{body}}').replaceAllText.replaceText).toContain('We would be delighted');
  });

  it('never logs member data', () => {
    const { ctx, p } = setup();
    call('confirmAddressee', ctx, { visitId: VISIT });
    call('createLetter', ctx, { visitId: VISIT });
    expect(p.logs.join(' ')).not.toMatch(/Jane|Doe|Embassy|example\.com/);
  });
});

describe('review and sign-off steps', () => {
  function withLetter() {
    const s = setup();
    call('confirmAddressee', s.ctx, { visitId: VISIT });
    call('createLetter', s.ctx, { visitId: VISIT });
    return s;
  }

  it('moves through review, accepted and back to draft', () => {
    const { ctx, p } = withLetter();
    expect(call('setLetterStatus', ctx, { visitId: VISIT, status: 'inReview' }).status).toBe('inReview');
    p.respond((r) => (r.url.includes(`/files/${COPY}/approvals`) ? json({}) : undefined));
    expect(call('letterComments', ctx, { visitId: VISIT })).toEqual({ comments: ['Jane Doe: Please shorten'], approval: null });
    expect(call('setLetterStatus', ctx, { visitId: VISIT, status: 'accepted' }).status).toBe('accepted');
    expect(call('setLetterStatus', ctx, { visitId: VISIT, status: 'draft' }).status).toBe('draft');
    expect(() => call('setLetterStatus', ctx, { visitId: VISIT, status: 'sentForSignature' })).toThrow(/desktop app/);
  });

  it('shares the Doc with both signers by Google email, then sets it to review', () => {
    const { ctx, p, state } = withLetter();
    let fail = true, approvals: unknown[] = [];
    p.respond((r) => (r.url.includes('canStartApproval') ? json({ capabilities: { canStartApproval: true } }) : undefined));
    p.respond((r) => (r.method === 'get' && r.url.includes(`/files/${COPY}/approvals`) ? json({ items: approvals }) : undefined));
    p.respond((r) => {
      if (!r.url.includes('/approvals:start')) return r.url.includes('/approvals/A1:cancel') ? json({ approvalId: 'A1' }) : undefined;
      approvals = [{ approvalId: 'A1', status: 'IN_PROGRESS', reviewerResponses: [{ reviewer: { displayName: 'Jane Doe' }, response: 'APPROVED' }, { reviewer: { displayName: 'John Doe' }, response: 'NO_RESPONSE' }] }];
      return json({ approvalId: 'A1' });
    });
    p.respond((r) => {
      if (!r.url.includes(`/files/${COPY}/permissions`)) return undefined;
      if (r.method === 'get') return json({ permissions: [{ emailAddress: 'jane.doe@example.com', role: 'writer' }] });
      return fail && r.body!.includes('john.doe') ? { status: 403, body: '{"error":{"message":"not allowed"}}' } : json({ id: '1' });
    });
    const shares = () => p.requests.filter((r) => r.method === 'post' && r.url.includes('/permissions'));
    expect(() => call('requestLetterReview', ctx, { visitId: VISIT })).toThrow(/John Doe.*already got the email.*still a draft/s);
    expect(state.opp.Invitation_Letter_Status__c).toBe('Draft');
    fail = false;
    expect(call('requestLetterReview', ctx, { visitId: VISIT })).toEqual({ sent: ['Jane Doe', 'John Doe'], owners: [], note: 'Approval requested from both.' });
    expect(JSON.parse(p.requests.find((r) => r.url.includes('/approvals:start'))!.body!)).toMatchObject({ reviewerEmails: ['jane.doe@example.com', 'john.doe@example.com'], fileContentChangeBehavior: 'RESET_APPROVAL' });
    expect(shares().slice(-2).map((r) => JSON.parse(r.body!))).toEqual([
      { type: 'user', role: 'writer', emailAddress: 'jane.doe@example.com' },
      { type: 'user', role: 'commenter', emailAddress: 'john.doe@example.com' },
    ]);
    expect(shares()[0].url).toContain('sendNotificationEmail=true');
    expect(state.opp.Invitation_Letter_Status__c).toBe('In review');
    expect(() => call('requestLetterReview', ctx, { visitId: VISIT })).toThrow(/Only a draft/);
    expect(call('letterComments', ctx, { visitId: VISIT }).approval).toMatchObject({ approved: false, summary: 'Jane Doe: approved · John Doe: no answer yet' });
    call('setLetterStatus', ctx, { visitId: VISIT, status: 'draft' });
    expect(p.requests.some((r) => r.url.includes('/approvals/A1:cancel'))).toBe(true);
  });

  it('still shares the Doc when Google offers no approval', () => {
    const { ctx, p } = withLetter();
    p.respond((r) => (r.url.includes(`/files/${COPY}/permissions`) ? json({}) : undefined));
    p.respond((r) => (r.url.includes('canStartApproval') ? json({ capabilities: { canStartApproval: false } }) : undefined));
    const r = call('requestLetterReview', ctx, { visitId: VISIT });
    expect(r.sent).toHaveLength(2);
    expect(r.note).toMatch(/does not offer approvals/);
    expect(p.requests.some((x) => x.url.includes('/approvals:start'))).toBe(false);
  });

  it('has nothing to review before the letter exists', () => {
    const { ctx } = setup();
    expect(() => call('setLetterStatus', ctx, { visitId: VISIT, status: 'inReview' })).toThrow(/no letter/);
  });

  it('marks the letter as sent only once it is signed', () => {
    const { ctx, state } = withLetter();
    expect(() => call('markLetterSent', ctx, { visitId: VISIT })).toThrow(/signed/);
    state.opp.Invitation_Letter_Status__c = 'Signed';
    expect(call('markLetterSent', ctx, { visitId: VISIT })).toEqual({ stage: 'Needs Analysis' });
    expect(sfPatches(state, 'Opportunity').at(-1)!.body).toEqual({ StageName: 'Needs Analysis' });
    expect(() => call('setLetterStatus', ctx, { visitId: VISIT, status: 'draft' })).toThrow(/already signed/);
  });
});
