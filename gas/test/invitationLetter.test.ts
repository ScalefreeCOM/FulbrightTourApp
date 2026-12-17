import { describe, expect, it } from 'vitest';
import {
  bodyPrompt, checkQuestion, concerns, contactWarning, dateProblem, dateRange, defaultSigners, documentName, fillRequests, hideTagRequests, missingSignatureTags,
  newAddressee, newSigner, oneLineAddress, parseBody, parseCheck, plainText, postalAddress, proposedAddressee, signatureTag,
  signerFirstName, signerLastName, statusFromSalesforce, statusSalesforceValue, statusStepIndex, STATUS_PICKLIST_VALUES, LETTER_STEPS, unfilledPlaceholders, values,
} from '../src/core/invitationLetter';
import type { Addressee, LetterContext } from '../src/core/invitationLetter';
import type { HostVisit } from '../src/core/types';

const NOW = new Date('2027-02-01T10:00:00Z');

function addressee(o: Partial<Addressee> = {}): Addressee {
  return newAddressee('003000000000001AAA', 'Jane Doe', {
    firstName: 'Jane', lastName: 'Doe', title: 'Ambassador', greeting: 'Dear Ambassador Doe:',
    lastModified: NOW.toISOString(), accountId: '001000000000001AAA', accountName: 'Example Embassy', ...o,
  });
}

function visit(): HostVisit {
  return {
    id: '006000000000001AAA', name: 'Example Embassy - Visit', stage: 'Qualification', accountId: '001000000000001',
    organization: 'Example Embassy', visitStart: '2027-05-12T09:30:00.000Z', visitEnd: '2027-05-12T11:00:00.000Z',
    recipientName: '', recipientEmail: '', recipientGreeting: '', location: 'Example Street 1, 10117 Berlin', speakers: [], documents: [],
  };
}

function context(body = 'We would be delighted to welcome {{tour}}.'): LetterContext {
  return {
    tourName: 'Study Tour Berlin 2027', city: 'Berlin', tourStart: '2027-05-10', tourEnd: '2027-05-14', visit: visit(), addressee: addressee(),
    address: 'Example Street 1\n10117 Berlin',
    signers: [
      newSigner('005000000000001AAA', 'Jane Doe', 'jane.doe@example.com', 'Executive Director', 'Example Commission'),
      newSigner('005000000000003AAA', 'John Doe', 'john.doe@example.com', 'Program Manager', 'Example Foundation'),
    ],
    body, date: NOW, topic: 'Digital Democracy', timeZone: 'UTC',
  };
}

describe('status', () => {
  it('round-trips through the picklist', () => {
    for (const s of LETTER_STEPS) expect(statusFromSalesforce(statusSalesforceValue(s))).toBe(s);
    expect(statusFromSalesforce('in REVIEW')).toBe('inReview');
    expect(statusFromSalesforce(null)).toBe('none');
    expect(statusFromSalesforce('Something else')).toBe('none');
    expect(STATUS_PICKLIST_VALUES).toEqual(['Draft', 'In review', 'Accepted', 'Sent for signature', 'Signed']);
    expect(statusStepIndex('accepted')).toBeLessThan(statusStepIndex('signed'));
  });
});

describe('addressee check', () => {
  it('a current official has no concerns', () => {
    expect(concerns(addressee(), 1, '001000000000001', NOW)).toEqual([]);
  });

  it('flags a former office holder and an acting one, but not "Pastor"', () => {
    for (const t of ['Former Ambassador', 'Ambassador (ret.) – retired', 'Ehemaliger Botschafter', 'Botschafter a. D.', 'Ex-Minister', 'Minister bis 2025']) {
      expect(concerns(addressee({ title: t }), 1, undefined, NOW).some((c) => c.kind === 'formerTitle'), t).toBe(true);
    }
    expect(concerns(addressee({ title: 'Acting Director' }), 1, undefined, NOW).some((c) => c.kind === 'provisionalTitle')).toBe(true);
    expect(concerns(addressee({ title: 'Pastor' }), 1, undefined, NOW)).toEqual([]);
  });

  it('reports the other concerns, none of them blocking', () => {
    const old = new Date(NOW.getTime() - 500 * 86400000).toISOString();
    const c = concerns(addressee({ title: '', greeting: '', lastModified: old, accountId: '001000000000999AAA' }), 2, '001000000000001', NOW);
    const kinds = c.map((x) => x.kind);
    expect(kinds).toEqual(expect.arrayContaining(['noTitle', 'noGreeting', 'severalVIPs', 'otherOrganization', 'stale']));
    expect(c.some((x) => x.blocking)).toBe(false);
    expect(c.find((x) => x.kind === 'otherOrganization')!.message).toContain('Example Embassy');
    const none = concerns(null, 0, undefined, NOW);
    expect(none.map((x) => x.kind)).toEqual(['noAddressee']);
    expect(none[0].blocking).toBe(true);
  });

  it('proposes the saved addressee, else the primary VIP, else the first', () => {
    const a = addressee({ id: '003A00000000000AAA' });
    const b = addressee({ id: '003B00000000000AAA', isPrimary: true });
    expect(proposedAddressee([a, b], undefined)?.id).toBe(b.id);
    expect(proposedAddressee([a, b], a.id)?.id).toBe(a.id);
    expect(proposedAddressee([a], '003X00000000000AAA')?.id).toBe(a.id);
    expect(proposedAddressee([], undefined)).toBeUndefined();
  });
});

describe('signers', () => {
  const users = [
    newSigner('005A00000000000AAA', 'Jane Doe', 'jane.doe@example.com'),
    newSigner('005B00000000000AAA', 'Jörg Example', 'joerg@example.com'),
    newSigner('005C00000000000AAA', 'John Doe', 'john.doe@example.com'),
  ];
  it('chooses defaults from the program, then from the configured names', () => {
    expect(defaultSigners(users, [], ['jorg', 'john.doe@example.com']).map((u) => u.id.slice(0, 4))).toEqual(['005B', '005C']);
    expect(defaultSigners(users, ['005C00000000000AAA', '005A00000000000AAA'], ['Jörg']).map((u) => u.id.slice(0, 4))).toEqual(['005C', '005A']);
    expect(defaultSigners(users, ['005A00000000000AAA'], ['Jane', 'John']).map((u) => u.id.slice(0, 4))).toEqual(['005A', '005C']);
    expect(defaultSigners(users, [], [])).toEqual([]);
    expect(signerFirstName(users[1])).toBe('Jörg');
    expect(signerLastName(users[1])).toBe('Example');
  });
});

describe('placeholders and Docs requests', () => {
  it('builds the values', () => {
    const v = values(context());
    expect(v.recipient_name).toBe('Jane Doe');
    expect(v.greeting).toBe('Dear Ambassador Doe:');
    expect(v.organization).toBe('Example Embassy');
    expect(v.dates).toBe('10–14 May 2027');
    expect(v.topic).toBe('Digital Democracy');
    expect(v.date).toBe('1 February 2027');
    expect(v.date_de).toBe('1. Februar 2027');
    expect(v.visit_date).toBe('12 May 2027');
    expect(v.visit_time).toBe('09:30–11:00');
    expect(v.signer2_organization).toBe('Example Foundation');
    expect(v.signature1).toBe('[signature:signer1________________________]');
  });

  it('formats the visit time in the given time zone', () => {
    expect(values({ ...context(), timeZone: 'Europe/Brussels' }).visit_time).toBe('11:30–13:00');
  });

  it('formats date ranges', () => {
    expect(dateRange('2027-04-30', '2027-05-03')).toBe('30 April – 3 May 2027');
    expect(dateRange('2027-05-10', '2027-05-10')).toBe('10 May 2027');
    expect(dateRange('2027-12-30', '2028-01-02')).toBe('30 December 2027 – 2 January 2028');
  });

  it('checks the program dates', () => {
    const v = ['2027-04-07', '2027-04-04'], today = '2026-12-17';
    expect(dateProblem('2027-04-04', '2027-04-07', v, today)).toBeNull();
    expect(dateProblem('2027-04-04', '2027-04-07', [], today)).toBeNull();
    const past = dateProblem('2026-12-14', '2026-12-14', v, today);
    expect(past?.blocking).toBe(true);
    expect(past?.message).toContain('14 December 2026');
    expect(past?.message).toContain('4–7 April 2027');
    expect(dateProblem('2027-04-07', '2027-04-04', v, today)?.blocking).toBe(true);
    expect(dateProblem('2027-09-10', '2027-09-14', v, today)?.blocking).toBe(true);
    expect(dateProblem('2027-04-05', '2027-04-07', v, today)?.blocking).toBe(false);
    expect(dateProblem('', '', [], today)?.blocking).toBe(true);
  });

  it('names the person in the address without the job title', () => {
    const line = 'Attn: {{recipient_salutation}} {{recipient_title}} {{recipient_name}} {{signature1}}';
    const filled = (salutation: string): string => fillRequests({ ...values(context()), recipient_salutation: salutation }, line)
      .reduce((t, r) => { const a = r.replaceAllText as any; return a ? t.split(a.containsText.text).join(a.replaceText) : t; }, line);
    expect(filled('Dr.').startsWith('Attn: Dr. Jane Doe [')).toBe(true);
    expect(filled('').startsWith('Attn: Jane Doe [')).toBe(true);
  });

  it('replaces the body first and adds a signature block when the template has none', () => {
    const v = values(context());
    const r = fillRequests(v, 'Hello {{recipient_name}}\n{{body}}\n');
    expect(r[0].insertText).toBeDefined();
    const replaced = r.map((x) => (x.replaceAllText as any)?.containsText?.text).filter(Boolean);
    expect(replaced[0]).toBe('{{body}}');
    expect(replaced).toContain('{{signature2}}');
    expect(replaced).toHaveLength(Object.keys(v).length);
    expect(fillRequests(v, '{{body}} {{signature1}} {{signature2}}')[0].insertText).toBeUndefined();
    expect(() => JSON.stringify({ requests: r })).not.toThrow();
  });

  it('leaves no empty lines between body paragraphs', () => {
    const r = fillRequests(values(context('One.\n\nTwo. \n \n\nThree.')), '{{body}} {{signature1}}');
    expect((r[0].replaceAllText as any).replaceText).toBe('One.\nTwo.\nThree.');
  });

  it('gives the topic details to the AI as background', () => {
    expect(bodyPrompt('S', values(context()), '', ' Who pays? ').prompt).toContain('BACKGROUND ON THE TOPIC:\nWho pays?\n');
    expect(bodyPrompt('S', values(context())).prompt).not.toContain('BACKGROUND');
  });

  it('names the configured contact and warns about signers', () => {
    const c = { ...context(), contact: 'Ms. Erika Example' };
    expect(bodyPrompt('Sample', values(c)).prompt).toContain('contact: Ms. Erika Example');
    expect(contactWarning('Contact Ms. Erika Example.', 'Sample', c.contact, c.signers)).toBe('');
    expect(contactWarning('Contact us.', 'Sample', c.contact, c.signers)).toContain('does not name');
    expect(contactWarning('Contact Mr. Doe.', 'Sample', '', c.signers)).toContain('names the signer');
    expect(contactWarning('Contact Mr. Doe.', 'Ask Mr. Doe.', '', c.signers)).toBe('');
  });

  it('finds unfilled placeholders and missing signature tags', () => {
    expect(unfilledPlaceholders('Dear {{greting}}, {{ city }} {{greting}}')).toEqual(['{{greting}}', '{{ city }}']);
    expect(missingSignatureTags('x [signature:signer1___] y')).toEqual(['signer2']);
    expect(missingSignatureTags(signatureTag(0) + signatureTag(1))).toEqual([]);
  });

  it('hides signature tags with UTF-16 indexes, in tables too', () => {
    const tag = signatureTag(1);
    const doc = {
      body: {
        content: [
          { paragraph: { elements: [{ startIndex: 1, textRun: { content: `Grüße \u{1F44B} ${tag}\n` } }] } },
          { table: { tableRows: [{ tableCells: [{ content: [{ paragraph: { elements: [{ startIndex: 60, textRun: { content: signatureTag(0) } }] } }] }] }] } },
        ],
      },
    };
    const r = hideTagRequests(doc);
    expect(r).toHaveLength(2);
    const range = (r[0].updateTextStyle as any).range;
    // "Grüße 👋 " = 6 + 2 (the emoji is two UTF-16 units) + 1 = 9 units
    expect(range.startIndex).toBe(1 + 9);
    expect(range.endIndex).toBe(1 + 9 + tag.length);
    expect((r[1].updateTextStyle as any).range.startIndex).toBe(60);
    expect(plainText(doc)).toContain(tag);
  });
});

describe('AI prompts', () => {
  it('builds and parses the body prompt', () => {
    const p = bodyPrompt('Sample {{organization}}', values(context()), 'Mention the panel');
    expect(p.prompt).toContain('organization: Example Embassy');
    expect(p.prompt).not.toContain('signature1');
    expect(p.prompt).not.toContain('signer');
    expect(p.prompt).not.toContain('John Doe');
    expect(p.system).toContain('only point of contact');
    expect(p.prompt).toContain('Mention the panel');
    expect(p.prompt).toContain('topic: Digital Democracy');
    expect(p.system).toContain('guiding topic');
    expect(p.system).toContain('formal');
    expect(parseBody('```json\n{"body": "Text\\n\\nMore"}\n```')).toBe('Text\n\nMore');
    expect(parseBody('no json')).toBeNull();
  });

  it('builds the check prompt and parses the answer', () => {
    const c = checkQuestion(addressee(), 'Example Embassy');
    expect(c).toContain('Jane Doe');
    expect(c).toContain('Ambassador');
    const sources = [{ title: 'example.com', url: 'https://example.com/staff' }];
    expect(parseCheck({ answer: '{"status": "current"}', sources })?.isCurrent).toBe(true);
    expect(parseCheck({ answer: '{"status": "current"}', sources: [] })?.isCurrent).toBe(false); // not confirmed without a source
    const check = parseCheck({ answer: '{"status": "former", "explanation": "Left in 2026.", "current_holder": "John Doe"}', sources });
    expect(check?.isCurrent).toBe(false);
    expect(check?.currentHolder).toBe('John Doe');
    expect(parseCheck({ answer: 'nonsense', sources })).toBeNull();
  });
});

describe('names and addresses', () => {
  it('names the document and formats addresses', () => {
    const name = (title: string, greeting = '', salutation = ''): string => documentName(newAddressee('003', 'Jane Doe', { firstName: 'Jane', lastName: 'Doe', title, greeting, salutation }), 'Example Embassy');
    expect(name('Ambassador Extraordinary and Plenipotentiary')).toBe('Letter to Ambassador Doe');
    expect(name('Deputy Director General, Example Department')).toBe('Letter to Deputy Director General Doe');
    expect(name('Head of Unit', 'Dear Ambassador Doe:')).toBe('Letter to Ambassador Doe');
    expect(name('Assistant to the Director', 'Dear Jane:', 'Ms.')).toBe('Letter to Ms. Doe');
    expect(name('Head of Unit')).toBe('Letter to Jane Doe');
    expect(documentName(null, 'Example Embassy')).toBe('Letter to Example Embassy');
    expect(postalAddress('Example Street 1', '10117', 'Berlin', '')).toBe('Example Street 1\n10117 Berlin');
    expect(oneLineAddress('Example Street 1\nBlock B', '10117', 'Berlin', 'Germany')).toBe('Example Street 1, Block B, 10117 Berlin, Germany');
  });
});
