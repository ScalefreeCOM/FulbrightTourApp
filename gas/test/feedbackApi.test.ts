import { afterEach, describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { createCtx } from '../src/server/registry';
import { feedbackApi } from '../src/server/feedbackApi';
import { handlers } from '../src/server/handlers';
import { setDocsImageInserter } from '../src/services/gasFacades';
import type { PhotoSlot } from '../src/services/gasFacades';
import { fakePlatform, json } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const VISIT = '006000000000001AAA';
const FORM_TEMPLATE = 'FORMTEMPLATE123';
const FORM = 'FEEDBACKFORM1234';
const REPORT_TEMPLATE = 'REPORTTEMPLATE12';
const REPORT = 'REPORTCOPY123456';
const FOLDER = 'TOURFOLDER12345';

const answer = (...values: string[]) => ({ textAnswers: { answers: values.map((value) => ({ value })) } });
const q = (id: string, title: string, question: Record<string, unknown>) => ({ title, questionItem: { question: { questionId: id, ...question } } });
const formJSON = {
  info: { title: 'Feedback: Berlin 2027' }, responderUri: 'https://docs.google.com/forms/d/e/published-id/viewform',
  items: [
    q('q_overall', 'How satisfied were you overall?', { scaleQuestion: { low: 1, high: 5 } }),
    q('q_name', 'Your name', { textQuestion: {} }),
    q('q_consent', 'May we quote your answers?', { choiceQuestion: { type: 'RADIO', options: [{ value: 'Yes, with my name' }, { value: 'Yes, but anonymously' }, { value: 'No' }] } }),
    q('q_high', 'What was your highlight?', { textQuestion: { paragraph: true } }),
  ],
};
const QUOTE = 'Meeting the members of parliament was the most inspiring part of the whole week.';
const responses = [
  { responseId: 'r1', answers: { q_overall: answer('5'), q_name: answer('Jane Doe'), q_consent: answer('Yes, with my name'), q_high: answer(QUOTE) } },
  { responseId: 'r2', answers: { q_overall: answer('4'), q_name: answer('John Roe'), q_consent: answer('No'), q_high: answer('Too many early mornings, but the content was very good and well organised overall.') } },
];

const reportDoc = { body: { content: [
  { startIndex: 1, endIndex: 9, paragraph: { elements: [{ startIndex: 1, textRun: { content: '{{body}}\n' } }] } },
  { startIndex: 9, endIndex: 19, paragraph: { elements: [{ startIndex: 9, textRun: { content: '{{photos}}\n' } }] } },
] } };

interface Opts { form?: boolean; responses?: unknown[]; previews?: boolean; originals?: boolean; reportTemplate?: boolean; ai?: boolean; drafts?: string[]; photosAnswer?: string }

const DRAFT = (lead = 'A week in Berlin. {{Q1}}') => JSON.stringify({ title: 'A week in Berlin', lead, sections: [{ heading: 'Visits', paragraphs: ['The group met Example Court.'] }], highlightQuotes: [] });

function setup(o: Opts = {}) {
  const p = fakePlatform({ now: new Date('2027-05-20T10:00:00Z') });
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({
    salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', feedbackFormTemplateId: FORM_TEMPLATE,
    reportTemplateId: o.reportTemplate === false ? '' : REPORT_TEMPLATE,
  }));
  p.scriptProps.set('timeZone', 'UTC');
  if (o.ai !== false) p.scriptProps.set(PROP.geminiKey, 'TEST-KEY');
  const campaign: Record<string, any> = {
    Id: PROGRAM, Name: 'Berlin 2027', StartDate: '2027-05-10', EndDate: '2027-05-14', Study_Tour_City__c: 'Berlin',
    Drive_Folder__c: `https://drive.google.com/drive/folders/${FOLDER}`,
    Feedback_Form__c: o.form === false ? '' : `https://docs.google.com/forms/d/${FORM}/edit`, Report_External__c: '', Report_Internal__c: '',
  };
  const fields = { Opportunity: ['Id', 'Visit_Start__c', 'Visit_End__c', 'Visit_Location__c'], Campaign: ['Id', 'Study_Tour_City__c', 'Drive_Folder__c', 'Feedback_Form__c', 'Feedback_Responses__c', 'Report_External__c', 'Report_Internal__c'] };
  p.respond((r) => {
    const m = r.url.match(/\/sobjects\/(\w+)\/describe$/);
    return m && (fields as any)[m[1]] ? json({ fields: (fields as any)[m[1]].map((name: string) => ({ name })) }) : undefined;
  });
  const sf = (needle: string, rows: unknown[]) => p.respond((r) => (r.url.includes('/query?q=') && decodeURIComponent(r.url).includes(needle) ? json({ records: rows, totalSize: rows.length }) : undefined));
  sf('FROM Campaign WHERE Id', [campaign]);
  sf('FROM OpportunityContactRole', [{ OpportunityId: VISIT, Contact: { Name: 'Jane Doe', Title: 'Judge' } }]);
  sf('FROM Opportunity WHERE CampaignId', [
    { Id: VISIT, Name: 'Example Court, Berlin, 2027', StageName: 'Closed Won', Account: { Name: 'Example Court' }, Visit_Start__c: '2027-05-12T09:30:00.000+0000' },
    { Id: '006000000000002AAA', Name: 'Example Agency, Berlin, 2027', StageName: 'Qualification', Account: { Name: 'Example Agency' }, Visit_Start__c: '2027-05-13T09:30:00.000+0000' },
  ]);
  sf('SELECT COUNT() FROM Lead', [1, 2, 3, 4]);
  sf('FROM CampaignMember', []);
  sf('FROM Event', []);
  p.respond((r) => {
    if (r.method === 'patch' && r.url.includes('/sobjects/Campaign/')) { Object.assign(campaign, JSON.parse(r.body!)); return { status: 204, body: '' }; }
    return undefined;
  });

  // Google Forms
  const formCalls: string[] = [];
  const formState = { title: formJSON.info.title };
  p.respond((r) => {
    if (!r.url.startsWith('https://forms.googleapis.com/v1/forms/')) return undefined;
    formCalls.push(`${r.method} ${r.url.split('/forms/')[1]}${r.body ? ' ' + r.body : ''}`);
    if (r.url.includes('/responses')) return json({ responses: o.responses ?? [] });
    if (r.method === 'post') return json({});
    return json({ ...formJSON, info: { title: formState.title } });
  });

  // Drive
  const drive: { op: string; detail?: string }[] = [];
  p.respond((r) => {
    if (r.url.includes('/copy') && r.url.includes(`/files/${FORM_TEMPLATE}`)) { drive.push({ op: 'copy form' }); return json({ id: FORM }); }
    if (r.url.includes('/copy') && r.url.includes(`/files/${REPORT_TEMPLATE}`)) { drive.push({ op: 'copy report' }); return json({ id: REPORT }); }
    if (r.method === 'patch' && r.url.includes('/drive/v3/files/')) { drive.push({ op: 'rename', detail: JSON.parse(r.body!).name }); return json({ id: 'x' }); }
    if (r.url.includes('upload/drive/v3/files')) { drive.push({ op: 'upload' }); return json({ id: 'HTMLDOC123456' }); }
    if (r.url.includes('alt=media')) return { status: 200, body: 'QUJD' };
    if (r.url.includes('/drive/v3/files?')) {
      const query = decodeURIComponent(r.url.match(/[?&]q=([^&]*)/)![1]);
      if (query.includes("name = 'Berlin 2027 – WhatsApp photos'")) return json({ files: o.previews === false ? [] : [{ id: 'PHOTOS1', name: 'Berlin 2027 – WhatsApp photos', mimeType: 'application/vnd.google-apps.folder' }] });
      if (query.includes("name = 'previews'")) return json({ files: [{ id: 'PREVIEWS1', name: 'previews', mimeType: 'application/vnd.google-apps.folder' }] });
      if (query.includes("'PREVIEWS1' in parents")) return json({ files: ['2027-05-12 10.00.00 Jane Doe [A].jpg', '2027-05-13 11.00.00 Jane Doe [B].jpg'].map((name, i) => ({ id: `PV${i + 1}`, name, mimeType: 'image/jpeg', modifiedTime: `2027-05-1${4 + i}T08:00:00Z` })) });
      if (query.includes("'PHOTOS1' in parents")) return json({ files: o.originals === false ? [] : [{ id: 'ORIG1', name: '2027-05-12 10.00.00 Jane Doe [A].jpg', mimeType: 'image/jpeg' }] });
      if (query.includes('with sources')) return json({ files: [] });
      return json({ files: [] });
    }
    return undefined;
  });

  // Docs
  const docs: any[][] = [];
  p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${REPORT}` ? json(reportDoc) : undefined));
  p.respond((r) => (r.url.includes('docs.googleapis.com') && r.url.endsWith(':batchUpdate') ? (docs.push(JSON.parse(r.body!).requests), json({})) : undefined));

  // AI
  const drafts = [...(o.drafts ?? [DRAFT()])];
  const aiCalls: string[] = [];
  p.respond((r) => {
    if (!r.url.includes('generativelanguage.googleapis.com')) return undefined;
    const body = r.body!;
    aiCalls.push(body.includes('You choose photos') ? 'photos' : body.includes('You edit report drafts') ? 'revision' : 'report');
    const text = body.includes('You choose photos') ? (o.photosAnswer ?? '{"photos":[{"id":"P1","caption":"The group outside the court"}]}') : (drafts.shift() ?? DRAFT());
    return json({ candidates: [{ content: { parts: [{ text }] } }] });
  });

  const inserted: { documentId: string; slots: PhotoSlot[] }[] = [];
  setDocsImageInserter({ insertImages: (documentId, slots) => { inserted.push({ documentId, slots }); return { inserted: slots.length, failed: 0 }; } });
  return { p, ctx: createCtx(p), campaign, formCalls, drive, docs, aiCalls, inserted };
}

afterEach(() => setDocsImageInserter(undefined));

describe('registration', () => {
  it('registers the feedback handlers', () => {
    for (const n of ['createFeedbackForm', 'fillFeedbackForm', 'loadFeedback', 'draftReport', 'draftInternalReport', 'photoStatus', 'feedbackFormInfo']) expect(handlers[n], n).toBeTypeOf('function');
  });
});

describe('feedback form', () => {
  it('copies the template into the tour folder, prepares it and links it on the program', () => {
    const { ctx, campaign, drive, formCalls } = setup({ form: false });
    const r = feedbackApi.createFeedbackForm(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ created: true, formId: FORM, url: `https://docs.google.com/forms/d/${FORM}/edit` });
    expect(drive[0]).toEqual({ op: 'copy form' });
    expect(campaign.Feedback_Form__c).toBe(`https://docs.google.com/forms/d/${FORM}/edit`);
    expect(formCalls.some((c) => c.includes('updateFormInfo') && c.includes('Feedback: Berlin 2027'))).toBe(true);
    expect(formCalls.some((c) => c.includes('setPublishSettings'))).toBe(true);
  });

  it('keeps an existing form', () => {
    const { ctx, drive } = setup();
    expect(feedbackApi.createFeedbackForm(ctx, { programId: PROGRAM })).toMatchObject({ created: false, formId: FORM });
    expect(drive).toEqual([]);
  });

  it('refuses to fill a form that has responses', () => {
    const { ctx } = setup({ responses });
    expect(() => feedbackApi.fillFeedbackForm(ctx, { programId: PROGRAM })).toThrow(/already has responses/);
    expect(() => feedbackApi.fillFeedbackForm(setup({ form: false }).ctx, { programId: PROGRAM })).toThrow(/no feedback form/);
  });

  it('fills a form without responses', () => {
    const { ctx } = setup();
    expect(feedbackApi.fillFeedbackForm(ctx, { programId: PROGRAM })).toMatchObject({ filled: expect.any(Array), waiting: expect.any(Array) });
  });
});

describe('loading feedback', () => {
  it('summarises with consent rules and keeps names out without consent', () => {
    const { ctx, p } = setup({ responses });
    const r = feedbackApi.loadFeedback(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ responseCount: 2, consented: 1, named: 1 });
    expect(r.quotes).toEqual([{ id: 'Q1', text: QUOTE, attribution: 'Jane Doe', question: 'What was your highlight?' }]);
    expect(JSON.stringify(r)).not.toContain('John Roe');
    expect(JSON.stringify(r)).not.toContain('early mornings');
    expect(r.ratings[0]).toMatchObject({ average: 4.5 });
    expect(p.logs.join(' ')).not.toContain('Jane');
  });

  it('says when there is no form', () => {
    expect(() => feedbackApi.loadFeedback(setup({ form: false }).ctx, { programId: PROGRAM })).toThrow(/no feedback form/);
  });
});

describe('reports', () => {
  it('drafts the publication report from the template, adds photos and links it', () => {
    const { ctx, campaign, aiCalls, docs, inserted, drive } = setup({ responses });
    const r = feedbackApi.draftReport(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ url: `https://docs.google.com/document/d/${REPORT}/edit`, linked: true, internal: false });
    expect(r.note).toContain('1 photo added');
    expect(r.note).toContain('left out (not Closed Won): Example Agency');
    expect(aiCalls).toEqual(['report', 'photos']);
    expect(campaign.Report_External__c).toBe(`https://docs.google.com/document/d/${REPORT}/edit`);
    expect(drive[0]).toEqual({ op: 'copy report' });
    expect(JSON.stringify(docs)).toContain('A week in Berlin');
    expect(JSON.stringify(docs)).toContain('{{photo:1}}');   // the token paragraph the image replaces
    expect(inserted).toHaveLength(1);
    expect(inserted[0]).toMatchObject({ documentId: REPORT, slots: [{ token: '{{photo:1}}', fileId: 'ORIG1' }] });
    expect(r.note).toContain('check that the people shown agree before publishing');
  });

  it('adds no photos when the previews are missing, and says so', () => {
    const { ctx, aiCalls, inserted, docs } = setup({ responses, previews: false });
    const r = feedbackApi.draftReport(ctx, { programId: PROGRAM }) as any;
    expect(r.note).toContain('no photos (the folder "Berlin 2027 – WhatsApp photos" does not exist yet)');
    expect(aiCalls).toEqual(['report']);
    expect(inserted).toEqual([]);
    expect(JSON.stringify(docs)).not.toContain('{{photo:1}}');
    expect(JSON.stringify(docs[docs.length - 1])).toContain('deleteContentRange');   // the marker is removed
  });

  it('skips a chosen preview whose original is missing', () => {
    const { ctx, inserted } = setup({ responses, originals: false });
    expect((feedbackApi.draftReport(ctx, { programId: PROGRAM }) as any).note).toContain('originals of the chosen previews were not found');
    expect(inserted).toEqual([]);
  });

  it('works without a report template through an HTML upload', () => {
    const { ctx, drive } = setup({ responses, reportTemplate: false, previews: false });
    const r = feedbackApi.draftReport(ctx, { programId: PROGRAM }) as any;
    expect(drive.some((d) => d.op === 'upload')).toBe(true);
    expect(r.url).toBe('https://docs.google.com/document/d/HTMLDOC123456/edit');
  });

  it('asks the AI for one revision when banned wording appears and accepts it if the quotes are kept', () => {
    const { ctx, aiCalls } = setup({ responses, previews: false, drafts: [DRAFT('An unparalleled week. {{Q1}}'), DRAFT('A good week. {{Q1}}')] });
    const r = feedbackApi.draftReport(ctx, { programId: PROGRAM }) as any;
    expect(aiCalls).toEqual(['report', 'revision']);
    expect(r.note).not.toContain('wording to check');
    const f = setup({ responses, previews: false, drafts: [DRAFT('An unparalleled week. {{Q1}}'), DRAFT('Another week.')] });
    expect((feedbackApi.draftReport(f.ctx, { programId: PROGRAM }) as any).note).toContain('wording to check: unparalleled');
  });

  it('drafts the internal report with a sources copy and needs responses', () => {
    const { ctx, campaign, drive } = setup({ responses, previews: false });
    const r = feedbackApi.draftInternalReport(ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ internal: true, linked: true });
    expect(r.sourcesUrl).toContain('/document/d/');
    expect(campaign.Report_Internal__c).toContain('/document/d/');
    expect(drive.filter((d) => d.op === 'copy report').length).toBe(2);   // the report and its copy with sources
    expect(() => feedbackApi.draftInternalReport(setup({ responses: [] }).ctx, { programId: PROGRAM })).toThrow(/no responses/);
    expect(() => feedbackApi.draftInternalReport(setup({ form: false }).ctx, { programId: PROGRAM })).toThrow(/feedback form/);
  });

  it('needs an AI key', () => {
    expect(() => feedbackApi.draftReport(setup({ ai: false }).ctx, { programId: PROGRAM })).toThrow(/API key/);
  });

  it('never logs member data', () => {
    const { ctx, p } = setup({ responses });
    feedbackApi.draftInternalReport(ctx, { programId: PROGRAM });
    expect(p.logs.join('\n')).not.toMatch(/Jane|Example Court|inspiring/);
  });
});

describe('photo status', () => {
  it('counts the previews and names the newest arrival', () => {
    const r = feedbackApi.photoStatus(setup().ctx, { programId: PROGRAM }) as any;
    expect(r).toMatchObject({ available: true, previews: 2, newestArrival: '2027-05-15T08:00:00Z', newestTaken: '2027-05-13T11:00:00' });
    expect(r.message).toContain('2 previews');
    expect(r.message).not.toContain('Jane');
  });
  it('explains when there are none', () => {
    expect(feedbackApi.photoStatus(setup({ previews: false }).ctx, { programId: PROGRAM })).toMatchObject({ available: false, previews: 0 });
  });
});
