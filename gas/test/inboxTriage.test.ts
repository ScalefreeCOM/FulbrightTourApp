import { describe, expect, it } from 'vitest';
import {
  answeredByThread, base64Decode, base64Encode, base64Url, buildRaw, classifyByRules, composeDraftBody, decodeBody, decodeUtf8, defaultGreeting, draftStatus,
  encodeHeader, ensureSignOff, hasUrgentKeyword, identify, isAutomated, parseDraft, parseGmailMessage, parseTriage, redact, replyCC, replyPrompt, replySubject,
  signOffFullName, signOffName, splitBody, stripHtml, stripQuoted, triagePrompt, utf8Bytes, wantsDraft, addressOf, displayNameOf, addressesOf, DEFAULT_ASSISTANT,
  TEAM_NAME,
} from '../src/core/inboxTriage';
import type { MailMessage, SenderIdentity, TourContext } from '../src/core/inboxTriage';

const tour: TourContext = { name: '2027 Luxembourg Study Tour', city: 'Luxembourg', start: '2027-04-10', end: '2027-04-15' };

function mail(over: Partial<MailMessage> = {}): MailMessage {
  return {
    id: 'm1', threadId: 't1', from: '"Doe, Jane" <jane.doe@court.example.lu>', to: 'me@fulbright.example.org, Max <max@example.com>', cc: 'colleague@fulbright.example.org',
    subject: 'Schedule', date: '2027-03-01T10:00:00.000Z', snippet: 'Hello', body: 'Please confirm the schedule.', labelIds: ['INBOX'], rfcMessageId: '<abc@court.example.lu>', references: '<r0@example.com>',
    ...over,
  };
}

describe('addresses', () => {
  it('reads names and addresses from headers', () => {
    expect(addressOf('"Doe, Jane" <Jane.Doe@Court.Example.lu>')).toBe('jane.doe@court.example.lu');
    expect(displayNameOf('"Doe, Jane" <jane.doe@court.example.lu>')).toBe('Doe, Jane');
    expect(displayNameOf('jane@example.com')).toBe('jane@example.com');
    expect(addressesOf('A <a@x.example.org>, "Doe, Jane" <j@y.example.org>, nonsense')).toEqual(['a@x.example.org', 'j@y.example.org']);
  });
});

describe('rules', () => {
  it('masks numbers that look like ID or phone data', () => {
    expect(redact('Passport C01X00T47 and phone 4915123456789, room 12')).toBe('Passport [REDACTED] and phone [REDACTED], room 12');
    expect(redact('Visit on 12 April at 10:30')).toBe('Visit on 12 April at 10:30');
  });

  it('recognises automated senders and urgent keywords', () => {
    expect(isAutomated('no-reply@example.com')).toBe(true);
    expect(isAutomated('jane.doe@example.com')).toBe(false);
    expect(hasUrgentKeyword({ subject: 'Deadline for the list', snippet: '' }, DEFAULT_ASSISTANT.urgentKeywords)).toBe(true);
    expect(hasUrgentKeyword({ subject: 'Hello', snippet: 'lunch' }, DEFAULT_ASSISTANT.urgentKeywords)).toBe(false);
    expect(hasUrgentKeyword({ subject: 'x', snippet: 'x' }, [''])).toBe(false);
  });

  const hosts = { emails: new Set(['host@ministry.example.lu']), domains: new Set(['court.example.lu']) };
  it('identifies the sender before any AI', () => {
    const rec = (kind: 'user' | 'contact' | 'lead') => ({ kind, id: 'X', name: 'Jane Doe' });
    expect(identify('a@example.com', [rec('user'), rec('contact')], hosts).kind).toBe('Team');
    expect(identify('a@example.com', [rec('contact')], hosts).kind).toBe('Official');
    expect(identify('host@ministry.example.lu', [], hosts).source).toBe('Host contact');
    expect(identify('anyone@court.example.lu', [], hosts).source).toBe('Host email domain');
    expect(identify('a@example.com', [rec('lead')], hosts).kind).toBe('Attendee');
    expect(identify('a@example.com', [], hosts).kind).toBe('Unknown');
  });

  it('officials and urgent mail are important; team and automated mail skip the AI', () => {
    const official: SenderIdentity = { kind: 'Official', source: 's' };
    const attendee: SenderIdentity = { kind: 'Attendee', source: 's' };
    const team: SenderIdentity = { kind: 'Team', source: 's' };
    const k = DEFAULT_ASSISTANT.urgentKeywords;
    expect(classifyByRules(mail(), official, k)).toMatchObject({ important: true, skipAi: false });
    expect(classifyByRules(mail(), attendee, k)).toMatchObject({ important: false, skipAi: false });
    expect(classifyByRules(mail({ subject: 'URGENT: visa' }), attendee, k).important).toBe(true);
    expect(classifyByRules(mail(), team, k).skipAi).toBe(true);
    expect(classifyByRules(mail({ from: 'no-reply@example.com' }), attendee, k).skipAi).toBe(true);
  });

  it('drafts only for mail that needs a reply and is not handled yet', () => {
    const t = parseTriage({ relatedToTour: true, needsReply: true, importance: 'normal', senderType: 'attendee' })!;
    const known: SenderIdentity = { kind: 'Attendee', source: 's' };
    expect(wantsDraft(known, t, false, false)).toBe(true);
    expect(wantsDraft(known, t, true, false)).toBe(false);
    expect(wantsDraft(known, t, false, true)).toBe(false);
    expect(wantsDraft({ kind: 'Team', source: 's' }, t, false, false)).toBe(false);
    expect(wantsDraft(known, undefined, false, false)).toBe(false);
    const unrelated = { ...t, relatedToTour: false };
    expect(wantsDraft({ kind: 'Unknown', source: 's' }, unrelated, false, false)).toBe(false);
    expect(wantsDraft(known, unrelated, false, false)).toBe(true);
  });

  it('knows a thread was answered by a later sent message', () => {
    const thread = [{ id: 'm1', labelIds: ['INBOX'], internalDate: 100 }, { id: 'm2', labelIds: ['SENT'], internalDate: 200 }];
    expect(answeredByThread(thread, 'm1')).toBe(true);
    expect(answeredByThread([thread[0]], 'm1')).toBe(false);
    expect(answeredByThread([{ id: 'm0', labelIds: ['SENT'], internalDate: 50 }, thread[0]], 'm1')).toBe(false);
  });
});

describe('prompts', () => {
  it('triage prompt carries the mail without quoted history and with numbers masked', () => {
    const m = mail({ body: 'Passport C01X00T47\n\nOn Mon, Jane wrote:\n> old text' });
    const p = triagePrompt(m, { kind: 'Official', source: 'contact in the database' }, tour);
    expect(p.system).toContain('"importance": "high"|"normal"|"low"');
    expect(p.prompt).toContain('sender lookup = Official (contact in the database)');
    expect(p.prompt).toContain('[REDACTED]');
    expect(p.prompt).not.toContain('old text');
    expect(p.prompt).toContain('Study tour: 2027 Luxembourg Study Tour');
    expect(p.prompt).toContain('10 April 2027 – 15 April 2027');
  });

  const base = { sender: 'Attendee' as const, signOffName: 'Jane', signOffFullName: 'Jane Doe', tour, knowledgeBase: 'The bus leaves at 8.', settings: DEFAULT_ASSISTANT };
  it('reply prompt: tone, knowledge base, closing rules and greeting', () => {
    const p = replyPrompt(mail(), { ...base, greeting: 'Dear Jane:' });
    expect(p.system).toContain('Tone: friendly, concise, professional');
    expect(p.system).toContain('an attendee of the study tour');
    expect(p.system).toContain('Start the body with exactly this greeting line: "Dear Jane:"');
    expect(p.system).toContain('and the name "Jane" on the next line');
    expect(p.system).toContain('Never ask anyone to send passport numbers');
    expect(p.prompt).toContain('The bus leaves at 8.');
    expect(p.prompt).toContain('--- EMAIL FROM ATTENDEE ---');
  });

  it('officials are signed with the full name and see the earlier thread', () => {
    const m = mail({ body: 'Thanks.\n\nOn Mon, Max wrote:\n> Dear Mr Doe, first line' });
    const p = replyPrompt(m, { ...base, sender: 'Official' });
    expect(p.system).toContain('full name "Jane Doe"');
    expect(p.system).toContain('formally');
    expect(p.prompt).toContain('EARLIER MESSAGES IN THIS THREAD');
    expect(p.prompt).toContain('first line');
    expect(replyPrompt(m, { ...base, signOffName: '' }).system).toContain('closing such as "Best regards,"');
  });
});

describe('sign-off and reply helpers', () => {
  it('sign-off names', () => {
    expect(signOffName('Jane Doe')).toBe('Jane');
    expect(signOffName('')).toBe(TEAM_NAME);
    expect(signOffFullName(' Jane Doe ')).toBe('Jane Doe');
    expect(signOffFullName(undefined)).toBe(TEAM_NAME);
  });

  it('adds a sign-off only when missing', () => {
    expect(ensureSignOff('Hello\n\nBest regards,\nJane', 'Jane')).toBe('Hello\n\nBest regards,\nJane');
    expect(ensureSignOff('Hello', 'Jane')).toBe('Hello\n\nBest regards,\nJane');
    expect(ensureSignOff('Hello\nViele Grüße\nJane Doe', 'Jane Doe', ['Jane'])).toBe('Hello\nViele Grüße\nJane Doe');
  });

  it('reply-all CCs leave out the sender and the own mailbox', () => {
    expect(replyCC(mail(), 'ME@fulbright.example.org')).toEqual(['max@example.com', 'colleague@fulbright.example.org']);
  });

  it('subjects and greetings', () => {
    expect(replySubject('Schedule')).toBe('Re: Schedule');
    expect(replySubject('AW: Plan')).toBe('AW: Plan');
    expect(defaultGreeting(undefined, 'Jane')).toBe('Dear Jane:');
    expect(defaultGreeting('', '')).toBe('To whom it may concern:');
    expect(defaultGreeting('  Sehr geehrte Frau Doe,  ', 'Jane')).toBe('Sehr geehrte Frau Doe,');
  });

  it('composes the draft with signature and quoted original', () => {
    const body = composeDraftBody('Hello Jane\n\nBest regards,\nJane', 'Jane Doe\nFulbright', mail({ body: 'Line one\nLine two\n> older' }));
    expect(body).toContain('Best regards,\nJane\n\nJane Doe\nFulbright\n\nOn 1 Mar 2027, 10:00 UTC, Doe, Jane wrote:\n> Line one\n> Line two');
    expect(body).not.toContain('older');
  });

  it('reads the model answers defensively', () => {
    expect(parseTriage({ relatedToTour: true, needsReply: false, importance: 'weird', senderType: 'x', topic: 'Visa' })).toMatchObject({ importance: 'normal', senderType: 'other', topic: 'Visa' });
    expect(parseTriage({ needsReply: true })).toBeUndefined();
    expect(parseTriage(null)).toBeUndefined();
    expect(parseDraft({ body: 'Hi', confident: true })).toEqual({ subject: undefined, body: 'Hi', confident: true, missingInfo: [] });
    expect(parseDraft({ body: ' ' })).toBeUndefined();
    expect(draftStatus({ body: 'Hi', confident: true, missingInfo: [] })).toContain('review and send');
    expect(draftStatus({ body: 'Hi [CHECK: date]', confident: true })).toContain('[CHECK]');
    expect(draftStatus({ body: 'Hi', confident: false })).toContain('[CHECK]');
  });
});

describe('mail bodies', () => {
  it('splits new text from quoted history in the usual formats', () => {
    expect(splitBody('Thanks!\n\nOn Mon, 1 Mar 2027, Jane wrote:\n> hi').new).toBe('Thanks!');
    expect(splitBody('Danke\n\nAm 01.03.2027 schrieb Jane:\n> hi').new).toBe('Danke');
    expect(splitBody('Ok\n\n-----Original Message-----\nFrom: x').quoted).toContain('Original Message');
    expect(splitBody('Ok\n\nFrom: Jane\nSent: Monday\nTo: me\nSubject: x\n\nbody').new).toBe('Ok');
    expect(splitBody('Ok\n> quoted').new).toBe('Ok');
    expect(stripQuoted('Only new')).toBe('Only new');
  });

  it('turns HTML into text and keeps link targets', () => {
    expect(stripHtml('<div>Hello<br>World</div><div>Next &amp; last</div>')).toBe('Hello\nWorld\nNext & last');
    expect(stripHtml('<a href="https://example.com/x">Site</a> <a href="mailto:a@example.com">a@example.com</a>')).toBe('Site (https://example.com/x) a@example.com');
    expect(stripHtml('<style>p{}</style><p>Hi</p>')).toBe('Hi');
  });
});

describe('bytes and base64', () => {
  it('round-trips umlauts and emoji through UTF-8 and base64url', () => {
    const text = 'Grüße aus Zürich – Straße 12 😀';
    expect(decodeUtf8(utf8Bytes(text))).toBe(text);
    expect(decodeBody(base64Url(utf8Bytes(text)))).toBe(text);
    expect(base64Encode(utf8Bytes('Man'))).toBe('TWFu');
    expect(base64Encode(utf8Bytes('Ma'))).toBe('TWE=');
    expect(base64Decode('TWE=')).toEqual([77, 97]);
  });

  it('falls back to Latin-1 for bytes that are no UTF-8', () => {
    expect(decodeUtf8([0xe4])).toBeNull();
    expect(decodeBody(base64Url([0x4d, 0xfc, 0x6c, 0x6c, 0x65, 0x72]))).toBe('Müller');
  });
});

describe('Gmail messages', () => {
  it('parses a full message with a multipart body', () => {
    const m = parseGmailMessage({
      id: 'a1', threadId: 't9', labelIds: ['INBOX', 'UNREAD'], snippet: 'Hi', internalDate: '1800000000000',
      payload: {
        mimeType: 'multipart/alternative',
        headers: [{ name: 'From', value: 'Jane <jane@example.com>' }, { name: 'Subject', value: 'Hello' }, { name: 'Message-ID', value: '<x@example.com>' }, { name: 'Cc', value: 'c@example.com' }],
        parts: [{ mimeType: 'text/html', body: { data: base64Url(utf8Bytes('<p>HTML</p>')) } }, { mimeType: 'text/plain', body: { data: base64Url(utf8Bytes('Plain text')) } }],
      },
    });
    expect(m).toMatchObject({ id: 'a1', threadId: 't9', from: 'Jane <jane@example.com>', subject: 'Hello', body: 'Plain text', cc: 'c@example.com', rfcMessageId: '<x@example.com>', labelIds: ['INBOX', 'UNREAD'] });
    expect(m.date).toBe(new Date(1800000000000).toISOString());
  });

  it('falls back to HTML and to defaults', () => {
    const m = parseGmailMessage({ id: 'a2', payload: { headers: [], parts: [{ mimeType: 'text/html', body: { data: base64Url(utf8Bytes('<div>Only html</div>')) } }] } });
    expect(m.body).toBe('Only html');
    expect(m.subject).toBe('(no subject)');
  });

  it('builds a raw message with threading headers and encoded subject', () => {
    const raw = buildRaw({ to: 'jane@example.com', cc: ['c@example.com'], subject: 'Re: Grüße', body: 'Hallo Zürich', inReplyTo: '<a@example.com>', references: '<r@example.com>' });
    const text = decodeBody(raw);
    expect(text).toContain('To: jane@example.com\r\nCc: c@example.com\r\nSubject: =?UTF-8?B?');
    expect(text).toContain('In-Reply-To: <a@example.com>');
    expect(text).toContain('References: <r@example.com> <a@example.com>');
    const b64 = text.split('\r\n\r\n')[1].replace(/\r\n/g, '');
    expect(decodeBody(b64)).toBe('Hallo Zürich');
    expect(encodeHeader('Plain')).toBe('Plain');
    expect(raw).not.toMatch(/[+/=]/);
  });
});
