import { describe, expect, it } from 'vitest';
import type { HostVisit } from '../src/core/types';
import { RESPONDENT_EMAIL_KEY, consent, highlights, internalReportPrompt, ordinal, ordinalDate, parseDraft, parseForm, parseResponses, quotedIds, reportFacts,
  reportPrompt, revisionPrompt, roles, strippingSignature, styleFindings, summarize } from '../src/core/feedback';
import type { Draft, Facts, Summary } from '../src/core/feedback';
import { internalReportHTML, reportHTML } from '../src/core/reportDocument';
import { wallOfDay } from '../src/core/agendaFromVisits';

const answer = (...values: string[]) => ({ textAnswers: { answers: values.map((value) => ({ value })) } });

const formJSON = {
  formId: 'form1', info: { title: 'Study Tour Feedback' }, responderUri: 'https://docs.google.com/forms/d/e/published-id/viewform',
  items: [
    { title: 'How satisfied were you overall?', questionItem: { question: { questionId: 'q_overall', scaleQuestion: { low: 1, high: 5 } } } },
    { title: 'Rate the visits', questionGroupItem: {
      grid: { columns: { type: 'RADIO', options: ['1', '2', '3', '4', '5'].map((value) => ({ value })) } },
      questions: [{ questionId: 'g_parl', rowQuestion: { title: 'Parliament' } }, { questionId: 'g_emb', rowQuestion: { title: 'Embassy' } }] } },
    { title: 'Would you recommend the tour?', questionItem: { question: { questionId: 'q_rec', choiceQuestion: { type: 'RADIO', options: [{ value: 'Yes' }, { value: 'No' }] } } } },
    { title: 'Your name (optional)', questionItem: { question: { questionId: 'q_name', textQuestion: {} } } },
    { title: 'Email', questionItem: { question: { questionId: 'q_mail', textQuestion: {} } } },
    { title: 'May we quote your answers in our report or in FRANKLY?', questionItem: { question: { questionId: 'q_consent', choiceQuestion: { type: 'RADIO', options: [{ value: 'Yes, with my name' }, { value: 'Yes, but anonymously' }, { value: 'No' }] } } } },
    { title: 'What was your highlight?', questionItem: { question: { questionId: 'q_high', textQuestion: { paragraph: true } } } },
    { title: 'Anything else?', questionItem: { question: { questionId: 'q_else', textQuestion: { paragraph: true } } } },
    { title: 'Section header without a question' },
  ],
};

const responsesJSON = [
  { responseId: 'r1', answers: { q_overall: answer('5'), g_parl: answer('5'), g_emb: answer('4'), q_rec: answer('Yes'), q_name: answer('Jane Doe'), q_mail: answer('jane@example.com'),
    q_consent: answer('Yes, with my name'), q_high: answer('Meeting the members of parliament was the most inspiring part of the whole week.'), q_else: answer('Great') } },
  { responseId: 'r2', answers: { q_overall: answer('4'), q_rec: answer('Yes'), q_name: answer('John Roe'), q_consent: answer('Yes, but anonymously'),
    q_high: answer('The discussion at the embassy gave me a completely new view on transatlantic relations.') } },
  { responseId: 'r3', answers: { q_overall: answer('3'), q_rec: answer('No'), q_name: answer('Max Muster'), q_consent: answer('No'),
    q_high: answer('Too many early mornings, but the content was very good and well organised overall.') } },
];

const facts = (over: Partial<Facts> = {}): Facts => ({ tourName: 'x', city: 'Example City', start: '2026-09-30', end: '2026-10-02', attendees: undefined, visits: [], agenda: [], timeZone: 'Europe/Brussels', ...over });

describe('feedback form', () => {
  it('parses the questions including grid rows', () => {
    const f = parseForm(formJSON);
    expect(f.title).toBe('Study Tour Feedback');
    expect(f.responderURL).toBe('https://docs.google.com/forms/d/e/published-id/viewform');
    expect(f.questions.length).toBe(9);   // the section header is not a question; the grid gives two rows
    expect(f.questions.find((q) => q.id === 'g_parl')?.title).toBe('Rate the visits – Parliament');
    expect(f.questions.find((q) => q.id === 'g_parl')?.kind).toEqual({ type: 'scale', low: 1, high: 5 });
    expect(f.questions.find((q) => q.id === 'q_high')?.kind.type).toBe('paragraph');
    expect(f.questions.find((q) => q.id === 'q_name')?.kind.type).toBe('text');
  });

  it('detects the consent, name and quote questions', () => {
    const r = roles(parseForm(formJSON));
    expect(r.consent?.id).toBe('q_consent');
    expect(r.name?.id).toBe('q_name');
    expect(r.quoteSources.map((q) => q.id)).toEqual(['q_high', 'q_else']);   // never name or email
    expect(roles(parseForm(formJSON), ['zustimmung']).consent).toBeUndefined();   // configured keywords override the built-in list
  });
});

describe('consent is conservative', () => {
  it.each([
    [['Yes, with my name'], 'named'], [['Ja, namentlich'], 'named'], [['Yes, but anonymously'], 'anonymous'], [['Yes, but not with my name'], 'anonymous'],
    [['Ja, aber nicht namentlich'], 'anonymous'], [['Yes'], 'anonymous'], [['I agree that my answers may be quoted'], 'anonymous'],
    [['No'], 'none'], [['Nein'], 'none'], [['I do not want to be quoted'], 'none'], [['No, not even anonymously'], 'none'],
    [['Nächstes Jahr vielleicht'], 'none'], [[], 'none'], [['  '], 'none'],
  ] as [string[], string][])('%j → %s', (a, expected) => { expect(consent(a)).toBe(expected); });
});

describe('summary', () => {
  it('uses only consented quotes with the chosen attribution', () => {
    const s = summarize(parseForm(formJSON), parseResponses(responsesJSON));
    expect(s.responseCount).toBe(3);
    expect(s.consented).toBe(2);
    expect(s.named).toBe(1);
    expect(s.quotes.map((q) => q.id)).toEqual(['Q1', 'Q2']);
    expect(s.quotes[0].attribution).toBe('Jane Doe');
    expect(s.quotes[1].attribution).toBeUndefined();   // anonymous: the name is never attached
    expect(s.quotes.some((q) => q.text.includes('early mornings'))).toBe(false);   // declined
    expect(s.quotes.some((q) => q.text === 'Great')).toBe(false);   // too short to be a quote
    const overall = s.ratings.find((r) => r.question === 'How satisfied were you overall?');
    expect(overall?.average).toBeCloseTo(4.0);
    expect(overall?.count).toBe(3);
    expect(s.ratings.find((r) => r.question === 'Rate the visits – Parliament')?.count).toBe(1);
    const rec = s.choices.find((c) => c.question === 'Would you recommend the tour?');
    expect(rec?.counts.map((c) => c.option)).toEqual(['Yes', 'No']);
    expect(rec?.counts.map((c) => c.count)).toEqual([2, 1]);
    expect(s.choices.some((c) => c.question.startsWith('May we quote'))).toBe(false);   // consent answers are not statistics
  });

  it('no consent question means no quotes', () => {
    const form = { ...formJSON, items: formJSON.items.filter((i) => !i.title.startsWith('May we')) };
    const s = summarize(parseForm(form), parseResponses(responsesJSON));
    expect(s.roles.consent).toBeUndefined();
    expect(s.quotes).toEqual([]);
  });

  it('handles a form that collects emails and asks for a quote to publish', () => {
    const q = (id: string, title: string, question: Record<string, unknown>) => ({ title, questionItem: { question: { questionId: id, ...question } } });
    const form = parseForm({ info: { title: 'Brussels 2026 Study Tour: Post-Trip Feedback' }, items: [
      q('sat', 'Overall, how satisfied were you with the Brussels Study Tour?', { ratingQuestion: { ratingScaleLevel: 5 } }),
      q('take', 'What was your single biggest takeaway or the most insightful moment from the trip?', { textQuestion: { paragraph: true } }),
      q('pub', 'Do you have a quote that we can publish with your name? If so, please type here, otherwise leave empty.', { textQuestion: {} }),
    ] });
    const rl = roles(form);
    expect(rl.publishQuote?.id).toBe('pub');
    expect(rl.consent).toBeUndefined();
    expect(rl.name).toBeUndefined();   // the quote question mentions "your name" but is not the name question
    const quote = 'The week in Brussels showed me how much the institutions depend on each other every day.';
    const s = summarize(form, [
      { sat: ['5'], take: ['Not to be quoted: a long private takeaway about the trip.'], pub: [quote], [RESPONDENT_EMAIL_KEY]: ['Jane@Example.com'] },
      { sat: ['4'], pub: ['  '], [RESPONDENT_EMAIL_KEY]: ['john@example.com'] },
    ], [], { 'jane@example.com': 'Jane Doe', 'john@example.com': 'John Roe' });
    expect(s.consented).toBe(1);
    expect(s.quotes.map((x) => x.text)).toEqual([quote]);
    expect(s.quotes[0].attribution).toBe('Jane Doe');
    expect(s.answers.map((x) => x.text)).toEqual(['Not to be quoted: a long private takeaway about the trip.']);
    expect(s.answers[0].attribution).toBeUndefined();

    const f = facts({ tourName: '2026.09 Brussels Study Tour', city: 'Brussels', attendees: 7 });
    const internal = internalReportPrompt(f, s).prompt, external = reportPrompt(f, s).prompt;
    for (const p of [internal, external]) {
      expect(p).not.toContain('2026.09');   // the program's database name is never used
      expect(p).toContain('European Fulbright Study Tour to Brussels');
    }
    expect(external).toContain('Overall, how satisfied were you with the Brussels Study Tour?: very positive');
    expect(external).not.toContain('average 4');
    expect(external).not.toContain('private takeaway');
    expect(internal).toContain('average 4.5');
    expect(internal).toContain('A1: Not to be quoted');
    for (const secret of ['Jane', 'John', 'example.com']) expect(internal).not.toContain(secret);

    const draft: Draft = { title: 'T', lead: 'Lead {{A1}}', sections: [{ heading: 'H', paragraphs: ['P {{Q1}} {{A1}}'] }], highlightQuotes: ['A1', 'Q1'] };
    // the publication report drops anonymous answers even if the AI used their markers
    const ext = reportHTML(draft, s);
    expect(ext).not.toContain('private takeaway');
    expect(ext).toContain('— Jane Doe');
    const int = internalReportHTML(draft, s, f);
    expect(int).toContain('<p style="color:#b71c1c"><b>INTERNAL');
    expect(int).toContain('“Not to be quoted: a long private takeaway about the trip.” — a participant');
    expect(int).toContain('— Jane Doe');
    expect(int).not.toContain('John');
  });

  it('keeps names and emails out of the prompt', () => {
    const s = summarize(parseForm(formJSON), parseResponses(responsesJSON));
    const p = reportPrompt(facts({ city: 'Example City', attendees: 25, visits: [{ organization: 'Example Parliament', speakers: ['Speaker A'] }] }), s).prompt;
    expect(p).toContain('Q1: ');
    expect(p).toContain('Example Parliament — speakers: Speaker A');
    expect(p).toContain('Number of participants: 25');
    for (const secret of ['Jane Doe', 'John Roe', 'Max Muster', 'jane@example.com', 'early mornings']) expect(p).not.toContain(secret);
  });

  it('leaves negative feedback out of the publication prompt', () => {
    const s: Summary = { responseCount: 3, roles: { quoteSources: [] }, choices: [], consented: 1, named: 1,
      ratings: [{ question: 'Overall experience?', average: 4.8, low: 1, high: 5, count: 3 }, { question: 'Transport?', average: 2.1, low: 1, high: 5, count: 3 }],
      quotes: [{ id: 'Q1', text: 'Brussels was eye-opening.', attribution: 'Jane Doe', question: '?' }], answers: [{ id: 'A1', text: 'Too rushed on Thursday.', question: '?' }] };
    const p = reportPrompt(facts({ city: 'Brussels' }), s).prompt;
    expect(p).toContain('Overall experience?: very positive');
    expect(p).not.toContain('Transport?');
    expect(p).toContain('Never quote or report negative feedback');
    expect(p).toContain('Use only quotes that are positive or appreciative');
    expect(p).not.toContain('Too rushed');
  });

  it('states the response rate and the writing rules in the internal prompt', () => {
    const s: Summary = { responseCount: 7, roles: { quoteSources: [] }, ratings: [], choices: [], quotes: [], consented: 0, named: 0, answers: [] };
    const f = facts({ attendees: 38, visits: [{ organization: 'Example Agency', speakers: ['Jane Doe, Adviser'] }] });
    const r = internalReportPrompt(f, s);
    expect(r.prompt).toContain('7 responses from 38 participants, a response rate of 18% — preliminary');
    expect(r.system).toContain('Never use these words or phrases');
    expect(r.system).toContain('at every visit, not only at some');
    expect(r.prompt).toContain("can't remember her name");
    expect(reportPrompt(f, undefined).system).toContain('Never use these words or phrases');
  });
});

describe('report facts', () => {
  it('uses only Closed Won visits', () => {
    const visit = (id: string, org: string, stage: string): HostVisit => ({ id, name: `Visit ${org}`, stage, organization: org, visitStart: '2026-09-30T08:00:00Z', recipientName: '', recipientEmail: '', recipientGreeting: '', location: '', speakers: [], documents: [] });
    const visits = [visit('006A', 'Example Ministry', 'Closed Won'), visit('006B', 'Example Agency', 'Qualification'), visit('006C', 'Example Council', 'Closed Lost')];
    const item = (title: string, kind: any, extra: Record<string, unknown> = {}) => ({ title, kind, start: '2026-09-30T08:00:00Z', end: '2026-09-30T09:00:00Z', location: '', details: '', publicItem: true, ...extra });
    const agenda = [item('Example Ministry', 'Host visit', { opportunityId: '006A' }), item('Example Agency', 'Host visit', { opportunityId: '006B', tentative: true }),
      item('Example Council', 'Host visit', { opportunityId: '006C' }), item('Unlinked visit', 'Host visit'), item('Maybe dinner', 'Restaurant', { tentative: true }), item('Welcome reception', 'Restaurant')];
    const { facts: f, excluded } = reportFacts({ name: '2026.09 Example Study Tour', city: 'Brussels', start: '2026-09-30', end: '2026-10-02', agenda }, visits, 12, { confirmed: 'Closed Won', declined: 'Closed Lost' });
    expect(f.visits.map((v) => v.organization)).toEqual(['Example Ministry']);
    expect(f.agenda.map((a) => a.title)).toEqual(['Welcome reception']);
    expect(new Set(excluded)).toEqual(new Set(['Example Agency', 'Example Council', 'Unlinked visit', 'Maybe dinner']));
    const prompt = reportPrompt(f, undefined).prompt;
    for (const name of ['Example Agency', 'Example Council', 'Unlinked visit', 'Maybe dinner']) expect(prompt).not.toContain(name);
  });
});

describe('drafts and writing rules', () => {
  it('decodes a draft from the AI output', () => {
    const text = '```json\n{"title": "T", "lead": "L", "sections": [{"heading": "H", "paragraphs": ["P {{Q1}}"]}], "highlightQuotes": []}\n```';
    expect(parseDraft(text)?.sections[0].paragraphs).toEqual(['P {{Q1}}']);
    expect(parseDraft('nonsense')).toBeNull();
  });

  it('removes a signature under an answer', () => {
    expect(strippingSignature('Thank you all for a memorable trip! Jane Doe', 'Jane Doe')).toBe('Thank you all for a memorable trip!');
    expect(strippingSignature('Great week. – Jane', 'Jane Doe')).toBe('Great week.');
    expect(strippingSignature('Great week.\nJANE DOE ', 'Jane Doe')).toBe('Great week.');
    expect(strippingSignature('I thanked Jane Doe', 'Jane Doe')).toBe('I thanked Jane Doe');
    expect(strippingSignature('Great week. Jane Doe', undefined)).toBe('Great week. Jane Doe');
    expect(strippingSignature('Jane Doe', 'Jane Doe')).toBe('Jane Doe');
  });

  it('uses ordinal days', () => {
    expect([1, 2, 3, 4, 11, 12, 13, 21, 22, 23, 30, 31].map(ordinal)).toEqual(['1st', '2nd', '3rd', '4th', '11th', '12th', '13th', '21st', '22nd', '23rd', '30th', '31st']);
    expect(ordinalDate(wallOfDay('2026-10-02'))).toBe('2nd October 2026');
    expect(ordinalDate(wallOfDay('2026-10-02'), false, false)).toBe('2nd');
  });

  it('finds rejected words and asks for a revision that keeps the markers', () => {
    const d: Draft = { title: 'Inside the Heart of Europe', lead: 'An unparalleled week.', sections: [{ heading: 'Visits', paragraphs: ['It was a deep-dive into EU summits. {{Q1}} [[V1]]'] }] };
    expect(styleFindings(d)).toEqual(['unparalleled', 'deep-dive', 'heart of Europe', 'EU summits']);
    expect(styleFindings({ title: 'A week in Example City', lead: 'Twenty alumni visited three institutions.', sections: [] })).toEqual([]);
    const r = revisionPrompt(d, styleFindings(d));
    expect(r.prompt).toContain('{{Q1}} [[V1]]');
    expect(r.prompt).toContain('“unparalleled”');
    expect([...quotedIds(d)]).toEqual(['Q1']);
  });

  it('highlights only known quotes that are not already in the text', () => {
    const quotes = [{ id: 'Q1', text: 'a', question: '' }, { id: 'Q2', text: 'b', question: '' }];
    const d: Draft = { title: 't', lead: 'x {{Q1}}', sections: [], highlightQuotes: ['Q1', 'Q2', 'Q2', 'Q9'] };
    expect(highlights(d, quotes).map((q) => q.id)).toEqual(['Q2']);
  });
});
