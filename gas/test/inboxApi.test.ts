import { beforeEach, describe, expect, it } from 'vitest';
import { inboxApi, PROP_INBOX } from '../src/server/inboxApi';
import { runTriggerScan } from '../src/server/triggers';
import { createCtx } from '../src/server/registry';
import { SF_PROP } from '../src/services/salesforce';
import { appendix, documentId, learningPrompt, parseFacts, textFromDocument } from '../src/services/knowledgeBase';
import { base64Url, decodeBody, utf8Bytes } from '../src/core/inboxTriage';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const SF = 'https://inst.example.my.salesforce.com/services/data/v62.0';
const GMAIL = 'https://gmail.googleapis.com/gmail/v1/users/me';
const KB_URL = 'https://docs.google.com/document/d/KBDOCUMENT1234567890/edit';

interface Mail { id: string; thread: string; from: string; subject: string; body: string; labels?: string[] }

const MAILS: Mail[] = [
  { id: 'm1', thread: 't1', from: '"Doe, Jane" <official@court.example.lu>', subject: 'Schedule for the visit', body: 'Please confirm the schedule for Tuesday.' },
  { id: 'm2', thread: 't2', from: 'Max Roe <attendee@example.com>', subject: 'Question about lunch', body: 'Thanks, see you there. Nothing else.' },
  { id: 'm3', thread: 't3', from: 'Colleague <team@example.com>', subject: 'Internal note', body: 'Please confirm the schedule internally.' },
  { id: 'm4', thread: 't4', from: 'no-reply@example.com', subject: 'Newsletter', body: 'Please confirm your subscription.' },
];

interface Setup {
  p: FakePlatform;
  gemini: { system: string; prompt: string }[];
  modifications: { id: string; body: any }[];
  drafts: { raw: string; threadId: string }[];
  mails: Mail[];
  pages: Record<string, { ids: string[]; next?: string }>;
  sent: string[];
  /** Looked at first for every Gmail call (path after /users/me). */
  gmailHook?: (path: string, method: string) => Partial<{ status: number; body: string }> | undefined;
}

function setup(opts: { ai?: boolean; salesforce?: boolean; mails?: Mail[] } = {}): Setup {
  const p = fakePlatform({ email: 'jane.doe@example.com' });
  p.scriptProps.set('config', JSON.stringify({
    salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', driveParentFolderId: 'D', agendaTemplateId: 'A',
    knowledgeBaseURL: KB_URL, googleChatSpace: 'spaces/AAAA',
  }));
  if (opts.ai !== false) p.scriptProps.set('secret.geminiKey', 'gemini-test-key');
  if (opts.salesforce !== false) { p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com'); }
  const s: Setup = { p, gemini: [], modifications: [], drafts: [], mails: opts.mails ?? MAILS, pages: {}, sent: [] };
  s.pages[''] = { ids: s.mails.map((m) => m.id) };

  // Salesforce
  p.respond((r) => {
    if (!r.url.startsWith(SF)) return undefined;
    const path = r.url.slice(SF.length);
    const describe = path.match(/^\/sobjects\/(\w+)\/describe$/);
    if (describe) {
      const names: Record<string, string[]> = {
        Campaign: ['Id', 'Name', 'Study_Tour_City__c', 'Knowledge_Base__c'], Opportunity: ['Id', 'Attendee_List_Recipient__c', 'Visit_Start__c'],
        Contact: ['Id', 'Greeting__c'], Lead: ['Id', 'FirstName', 'LastName', 'Email', 'Company', 'Title', 'Website', 'Greeting__c', 'LeadSource', 'Description'],
      };
      return json({ fields: (names[describe[1]] ?? []).map((name) => ({ name, createable: name !== 'Id' })) });
    }
    if (!path.startsWith('/query?q=')) return undefined;
    const q = decodeURIComponent(path.slice('/query?q='.length));
    if (q.includes('FROM Campaign WHERE Id')) return json({ records: [{ Id: '701A', Name: '2027 Luxembourg Study Tour', StartDate: '2027-04-10', EndDate: '2027-04-15', Study_Tour_City__c: 'Luxembourg', Knowledge_Base__c: '' }] });
    if (q.includes('FROM Opportunity WHERE CampaignId')) return json({ records: [{ Id: '006A', Name: 'Court visit', StageName: 'Closed Won', AccountId: '001A', Account: { Name: 'Example Court', Website: 'https://court.example.lu' }, Attendee_List_Recipient__c: null, Attendee_List_Recipient__r: null }] });
    if (q.includes('FROM OpportunityContactRole WHERE OpportunityId IN')) return json({ records: [] });
    if (q.includes('FROM OpportunityContactRole')) return json({ totalSize: 0, records: [] });
    if (q.includes('FROM Contact WHERE AccountId')) return json({ records: [] });
    if (q.includes('FROM Contact WHERE Email IN')) {
      return json({ records: q.includes('official@court.example.lu') ? [{ Id: '003A', Name: 'Jane Doe', Email: 'official@court.example.lu', AccountId: '001A', Account: { Name: 'Example Court' }, Greeting__c: 'Dear Dr. Doe,' }] : [] });
    }
    if (q.includes('FROM Lead WHERE Email IN')) return json({ records: q.includes('attendee@example.com') ? [{ Id: '00QA', Name: 'Max Roe', Email: 'attendee@example.com', Company: 'Example Org' }] : [] });
    if (q.includes('FROM User WHERE Email IN')) return json({ records: q.includes('team@example.com') ? [{ Id: '005A', Name: 'Colleague', Email: 'team@example.com' }] : [] });
    if (q.includes('FROM User WHERE Email =')) return json({ records: [{ Name: 'Jane Doe' }] });
    return undefined;
  });

  // Gmail
  const labels = [{ id: 'L_IMP', name: 'Study Tour/Important' }, { id: 'L_ANS', name: 'Study Tour/Answered' }];
  p.respond((r) => {
    if (!r.url.startsWith(GMAIL)) return undefined;
    const path = r.url.slice(GMAIL.length);
    const hooked = s.gmailHook?.(path, r.method ?? 'get');
    if (hooked) return hooked;
    if (path.startsWith('/messages?')) {
      const token = decodeURIComponent(path.match(/pageToken=([^&]+)/)?.[1] ?? '');
      const page = s.pages[token] ?? { ids: [] };
      return json({ messages: page.ids.map((id) => ({ id })), ...(page.next ? { nextPageToken: page.next } : {}), resultSizeEstimate: page.ids.length });
    }
    const full = path.match(/^\/messages\/(\w+)\?format=full/);
    if (full) {
      const m = s.mails.find((x) => x.id === full[1]);
      if (!m) return { status: 404, body: '{"error":{"message":"Not found"}}' };
      return json({
        id: m.id, threadId: m.thread, labelIds: m.labels ?? ['INBOX'], snippet: m.body.slice(0, 30), internalDate: String(Date.UTC(2027, 2, 1, 10, 0) + Number(m.id.slice(1))),
        payload: { mimeType: 'text/plain', headers: [{ name: 'From', value: m.from }, { name: 'To', value: 'jane.doe@example.com' }, { name: 'Subject', value: m.subject }, { name: 'Message-ID', value: `<${m.id}@example.com>` }], body: { data: base64Url(utf8Bytes(m.body)) } },
      });
    }
    const modify = path.match(/^\/messages\/(\w+)\/modify$/);
    if (modify) { s.modifications.push({ id: modify[1], body: JSON.parse(r.body!) }); return json({}); }
    if (/^\/(messages|drafts)\/send/.test(path)) { s.sent.push(path); return json({}); }
    if (path.startsWith('/threads/')) return json({ messages: [{ id: path.match(/threads\/(\w+)/)![1].replace('t', 'm'), labelIds: ['INBOX'], internalDate: '1' }] });
    if (path === '/profile') return json({ emailAddress: 'jane.doe@example.com' });
    if (path === '/labels') return json({ labels });
    if (path === '/settings/sendAs') return json({ sendAs: [{ isDefault: true, signature: '<div>Jane Doe</div>' }] });
    if (path.startsWith('/drafts?')) return json({ drafts: [] });
    if (path === '/drafts' && r.method === 'post') {
      const msg = JSON.parse(r.body!).message;
      s.drafts.push({ raw: msg.raw, threadId: msg.threadId });
      return json({ id: `D${s.drafts.length}`, message: { id: `DM${s.drafts.length}`, threadId: msg.threadId } });
    }
    return undefined;
  });

  // Docs
  p.respond((r) => (r.url.startsWith('https://docs.googleapis.com/v1/documents/KBDOCUMENT1234567890') && r.method === 'get'
    ? json({ body: { content: [{ paragraph: { elements: [{ textRun: { content: 'The bus leaves at 8.\n' } }] } }] } }) : undefined));

  // Gemini
  p.respond((r) => {
    if (!r.url.includes('generativelanguage.googleapis.com')) return undefined;
    const body = JSON.parse(r.body!);
    const system: string = body.systemInstruction.parts[0].text;
    const prompt: string = body.contents[0].parts[0].text;
    s.gemini.push({ system, prompt });
    let answer: unknown;
    if (system.includes('You triage')) {
      const needs = prompt.includes('Please confirm');
      answer = { relatedToTour: true, senderType: 'attendee', importance: 'normal', needsReply: needs, topic: needs ? 'Schedule' : 'Lunch', reason: 'x' };
    } else if (system.includes('You draft replies')) {
      answer = { subject: 'Re: x', body: 'Dear Jane,\n\nThe bus leaves at 8.', confident: true, missingInfo: [] };
    } else if (system.includes('You extract contact details')) {
      answer = { people: [{ email: 'new.person@other.example.net', firstName: 'New', lastName: 'Person', company: 'Other Org', jobTitle: 'Director', isPerson: true }] };
    } else answer = { newFacts: ['The bus leaves at 8.', 'Contact jane@example.com for details.'] };
    return json({ candidates: [{ content: { parts: [{ text: JSON.stringify(answer) }] } }] });
  });
  return s;
}

const ctxOf = (s: Setup) => createCtx(s.p);

describe('scanInbox', () => {
  let s: Setup;
  beforeEach(() => { s = setup(); });

  it('classifies by rules first, triages with the AI, labels and drafts, and never sends', () => {
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(r.scanned).toBe(4);
    expect(r.remaining).toBe(0);
    expect(r.cursor).toBe('');
    const by = Object.fromEntries(r.items.map((i: any) => [i.id, i]));
    expect(by.m1).toMatchObject({ kind: 'Official', important: true, hasDraft: true, answered: false });
    expect(by.m1.status).toContain('Draft ready');
    expect(by.m2).toMatchObject({ kind: 'Attendee', important: false, hasDraft: false, status: 'No reply needed' });
    expect(by.m3).toMatchObject({ kind: 'Team', status: 'Team' });
    expect(by.m4.kind).toBe('Unknown');
    expect(r.items[0].id).toBe('m1'); // important first

    // AI only for m1 and m2: not for team mail, not for the automated sender
    const triages = s.gemini.filter((g) => g.system.includes('You triage'));
    expect(triages).toHaveLength(2);
    expect(triages.every((g) => !g.prompt.includes('Internal note') && !g.prompt.includes('Newsletter'))).toBe(true);

    // the important label with a star, the draft in the thread with reply headers
    expect(s.modifications).toEqual([{ id: 'm1', body: { addLabelIds: ['L_IMP', 'STARRED'] } }]);
    expect(s.drafts).toHaveLength(1);
    expect(s.drafts[0].threadId).toBe('t1');
    const raw = decodeBody(s.drafts[0].raw);
    expect(raw).toContain('To: official@court.example.lu');
    expect(raw).toContain('Subject: Re: Schedule for the visit');
    expect(raw).toContain('In-Reply-To: <m1@example.com>');
    const text = decodeBody(raw.split('\r\n\r\n')[1].replace(/\r\n/g, ''));
    expect(text).toContain('Jane Doe'); // full name for officials, then the Gmail signature
    expect(text).toContain('wrote:\n> Please confirm the schedule for Tuesday.');
    expect(s.sent).toEqual([]);
    expect(s.p.requests.some((q) => /\/(messages|drafts)\/send/.test(q.url))).toBe(false);
  });

  it('uses the knowledge base and the program in the draft prompt', () => {
    inboxApi.scanInbox(ctxOf(s), { programId: '701A' });
    const draft = s.gemini.find((g) => g.system.includes('You draft replies'))!;
    expect(draft.prompt).toContain('The bus leaves at 8.');
    expect(draft.prompt).toContain('Study tour: 2027 Luxembourg Study Tour');
    expect(draft.prompt).toContain('City: Luxembourg');
    expect(draft.system).toContain('official of an institution');
    expect(draft.system).toContain('Start the body with exactly this greeting line: "Dear Dr. Doe,"');
  });

  it('stores only message ids, and does not ask the AI twice for the same mail', () => {
    inboxApi.scanInbox(ctxOf(s), { programId: '701A' });
    const stored = s.p.userProps.get(PROP_INBOX.handled)!;
    expect(JSON.parse(stored).sort()).toEqual(['m1', 'm2']);
    for (const k of s.p.userProps.keys()) {
      const v = s.p.userProps.get(k)!;
      expect(v).not.toContain('Schedule for the visit');
      expect(v).not.toContain('Please confirm');
    }
    const calls = s.gemini.length;
    const again = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(s.gemini.length).toBe(calls);
    expect(again.items.find((i: any) => i.id === 'm1').important).toBe(true);
  });

  it('does not log mail texts', () => {
    inboxApi.scanInbox(ctxOf(s), { programId: '701A' });
    expect(s.p.logs.join('\n')).not.toMatch(/Schedule|official@|Tuesday/);
  });

  it('resumes with the cursor across pages and chunks', () => {
    s.pages[''] = { ids: ['m1', 'm2', 'm3'], next: 'TOK2' };
    s.pages.TOK2 = { ids: ['m4'] };
    const first = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(first.scanned).toBe(3);
    expect(first.remaining).toBeGreaterThan(0);
    expect(JSON.parse(first.cursor)).toMatchObject({ t: 'TOK2', o: 0, n: 3 });
    const second = inboxApi.scanInbox(ctxOf(s), { programId: '701A', cursor: first.cursor }) as any;
    expect(second.items.map((i: any) => i.id)).toEqual(['m4']);
    expect(second.remaining).toBe(0);
    expect(second.cursor).toBe('');
  });

  it('works through a page in small chunks', () => {
    const many: Mail[] = Array.from({ length: 8 }, (_, i) => ({ id: `m${i + 1}`, thread: `t${i + 1}`, from: 'Max Roe <attendee@example.com>', subject: `S${i}`, body: 'Thanks.' }));
    s = setup({ mails: many });
    const a = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(a.scanned).toBe(6);
    expect(JSON.parse(a.cursor)).toMatchObject({ t: '', o: 6, n: 6 });
    const b = inboxApi.scanInbox(ctxOf(s), { programId: '701A', cursor: a.cursor }) as any;
    expect(b.items.map((i: any) => i.id).sort()).toEqual(['m7', 'm8']);
    expect(b.remaining).toBe(0);
  });

  it('stops a chunk when the time is used up but always makes progress', () => {
    const ctx = ctxOf(s);
    const slow = s.p.http;
    let t = 0;
    s.p.now = () => new Date(Date.UTC(2027, 0, 1) + (t += 100_000));
    s.p.http = slow;
    const r = inboxApi.scanInbox(ctx, { programId: '701A' }) as any;
    expect(r.scanned).toBeGreaterThanOrEqual(1);
    expect(r.scanned).toBeLessThan(4);
    expect(r.remaining).toBeGreaterThan(0);
  });

  it('marks mail answered when the user replied in the thread', () => {
    s.gmailHook = (path) => (path.startsWith('/threads/t2')
      ? json({ messages: [{ id: 'm2', labelIds: ['INBOX'], internalDate: '1' }, { id: 'x', labelIds: ['SENT'], internalDate: '5' }] }) : undefined);
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(r.items.find((i: any) => i.id === 'm2')).toMatchObject({ answered: true, status: 'Answered' });
    expect(s.modifications).toContainEqual({ id: 'm2', body: { addLabelIds: ['L_ANS'] } });
    // an answered mail is not triaged and gets no draft
    expect(s.gemini.filter((g) => g.system.includes('You triage')).some((g) => g.prompt.includes('Question about lunch'))).toBe(false);
  });

  it('without an AI key it sorts by rules only and drafts nothing', () => {
    s = setup({ ai: false });
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(s.gemini).toHaveLength(0);
    expect(s.drafts).toHaveLength(0);
    expect(r.items.find((i: any) => i.id === 'm1')).toMatchObject({ important: true, hasDraft: false, status: 'Checked' });
    expect(s.p.userProps.get(PROP_INBOX.handled)).toBe('[]');
  });

  it('warns and still scans when Salesforce is not connected', () => {
    s = setup({ salesforce: false });
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(r.warnings.join(' ')).toMatch(/Salesforce is not connected/);
    expect(r.items.every((i: any) => i.kind === 'Unknown')).toBe(true);
  });

  it('skips a message that was deleted meanwhile', () => {
    s.pages[''] = { ids: ['m1', 'gone', 'm2'] };
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(r.items.map((i: any) => i.id).sort()).toEqual(['m1', 'm2']);
    expect(r.scanned).toBe(3);
  });

  it('remembers the program for the trigger', () => {
    inboxApi.scanInbox(ctxOf(s), { programId: '701A' });
    expect(s.p.userProps.get(PROP_INBOX.program)).toBe('701A');
  });
});

describe('draftReply', () => {
  it('creates one Gmail draft with the AI reply and returns where to review it', () => {
    const s = setup();
    const r = inboxApi.draftReply(ctxOf(s), { programId: '701A', messageId: 'm2' }) as any;
    expect(r.gmailUrl).toBe('https://mail.google.com/mail/u/0/#drafts?compose=DM1');
    expect(r.confident).toBe(true);
    expect(r.body).toContain('The bus leaves at 8.');
    expect(r.body.endsWith('Best regards,\nJane')).toBe(true); // first name for members
    expect(s.drafts).toHaveLength(1);
    expect(s.drafts[0].threadId).toBe('t2');
    expect(s.p.requests.some((q) => /\/(messages|drafts)\/send/.test(q.url))).toBe(false);
  });

  it('refuses a second draft in the same thread unless forced', () => {
    const s = setup();
    s.gmailHook = (path) => (path.startsWith('/drafts?') ? json({ drafts: [{ id: 'D0', message: { id: 'DM0', threadId: 't2' } }] }) : undefined);
    expect(() => inboxApi.draftReply(ctxOf(s), { programId: '701A', messageId: 'm2' })).toThrow(/already a draft/);
    expect(s.drafts).toHaveLength(0);
    expect((inboxApi.draftReply(ctxOf(s), { programId: '701A', messageId: 'm2', force: true }) as any).gmailUrl).toContain('compose=DM1');
  });

  it('a scan does not draft again where a draft exists', () => {
    const s = setup();
    s.gmailHook = (path) => (path.startsWith('/drafts?') ? json({ drafts: [{ id: 'D0', message: { id: 'DM0', threadId: 't1' } }] }) : undefined);
    const r = inboxApi.scanInbox(ctxOf(s), { programId: '701A' }) as any;
    expect(s.drafts).toHaveLength(0);
    expect(r.items.find((i: any) => i.id === 'm1')).toMatchObject({ hasDraft: true, status: 'Draft in Gmail' });
  });

  it('needs an AI key', () => {
    const s = setup({ ai: false });
    expect(() => inboxApi.draftReply(ctxOf(s), { programId: '701A', messageId: 'm2' })).toThrow(/API key/);
    expect(s.drafts).toHaveLength(0);
  });
});

describe('contactsFromEmails and addContactFromEmail', () => {
  const HEADERS: Record<string, { from: string; to: string; subject: string }> = {
    h1: { from: '"New Person" <new.person@other.example.net>', to: 'jane.doe@example.com', subject: 'Hello' },
    h2: { from: 'jane.doe@example.com', to: 'official@court.example.lu, "Roe, Max" <attendee@example.com>', subject: 'Visit' },
    h3: { from: 'team@example.com', to: 'jane.doe@example.com', subject: 'Internal' },
  };
  function contactsSetup(): Setup {
    const s = setup();
    s.gmailHook = (path) => {
      if (path.startsWith('/messages?') && decodeURIComponent(path).includes('after:')) return json({ messages: [{ id: 'h1' }, { id: 'h2' }, { id: 'h3' }] });
      const meta = path.match(/^\/messages\/(h\d)\?format=metadata/);
      if (meta) {
        const h = HEADERS[meta[1]];
        return json({ id: meta[1], threadId: 'T', internalDate: '1800000000000', payload: { headers: [{ name: 'From', value: h.from }, { name: 'To', value: h.to }, { name: 'Subject', value: h.subject }] } });
      }
      if (path.startsWith('/messages/h1?format=full')) return json({ id: 'h1', threadId: 'T', payload: { mimeType: 'text/plain', headers: [], body: { data: base64Url(utf8Bytes('Hello\n\nNew Person\nDirector, Other Org')) } } });
      return undefined;
    };
    return s;
  }

  it('finds people missing in Salesforce and reads their details with the AI', () => {
    const s = contactsSetup();
    const r = inboxApi.contactsFromEmails(ctxOf(s), { programId: '701A' }) as any;
    expect(r.scannedMails).toBe(3);
    expect(r.query).toContain('court.example.lu');
    expect(r.query).toContain('"Luxembourg"');
    // everyone else is known: the official is a contact on the visit's organisation (not yet linked), the attendee is a lead (skipped as participant or related), the colleague is a user
    expect(r.newPeople.map((c: any) => c.address)).toEqual(['new.person@other.example.net']);
    expect(r.newPeople[0]).toMatchObject({ firstName: 'New', lastName: 'Person', organization: 'Other Org', title: 'Director', selected: true });
    expect(r.aiRead).toBe(1);
    expect(r.unlinked.map((c: any) => c.address)).toContain('official@court.example.lu');
    const official = r.unlinked.find((c: any) => c.address === 'official@court.example.lu');
    expect(official).toMatchObject({ visitId: '006A', reason: 'same organization' });
    expect(r.visits.map((v: any) => v.id)).toEqual(['006A']);
    // the signature, not the whole mail, goes to the AI
    expect(s.gemini.find((g) => g.system.includes('You extract'))!.prompt).toContain('Director, Other Org');
    expect(s.p.logs.join('\n')).not.toMatch(/new\.person|Other Org/);
  });

  it('works without an AI key (names from the headers)', () => {
    const s = contactsSetup();
    s.p.scriptProps.remove('secret.geminiKey');
    const r = inboxApi.contactsFromEmails(ctxOf(s), { programId: '701A' }) as any;
    expect(r.aiRead).toBe(0);
    expect(r.newPeople[0]).toMatchObject({ firstName: 'New', lastName: 'Person', organization: 'Example', selected: true });
  });

  const writes = (s: Setup) => s.p.requests.filter((q) => q.method === 'post' && q.url.startsWith(SF) && !q.url.includes('/query'));

  it('writes to Salesforce only after an explicit confirmation', () => {
    const s = contactsSetup();
    const args = { programId: '701A', email: 'new.person@other.example.net', name: 'New Person', organization: 'Other Org' };
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), args)).toThrow(/confirm/);
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { ...args, confirm: 'yes' })).toThrow(/confirm/);
    expect(writes(s)).toHaveLength(0);
  });

  it('creates a lead with the mapped fields', () => {
    const s = contactsSetup();
    s.p.respond((r) => (r.url === `${SF}/sobjects/Lead` && r.method === 'post' ? json({ id: '00QNEW', success: true }) : undefined));
    const r = inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'New.Person@other.example.net', name: 'PERSON New', organization: 'Other Org', title: 'Director', confirm: true }) as any;
    expect(r).toMatchObject({ action: 'lead_created', id: '00QNEW' });
    const body = JSON.parse(writes(s).find((q) => q.url.endsWith('/sobjects/Lead'))!.body!);
    expect(body).toMatchObject({ FirstName: 'New', LastName: 'Person', Email: 'new.person@other.example.net', Company: 'Other Org', Title: 'Director', Website: 'other.example.net', LeadSource: 'Other', Greeting__c: 'Dear New:' });
    expect(body.CampaignId).toBeUndefined();
  });

  it('creates a contact on a given organisation and relates it to the visit', () => {
    const s = contactsSetup();
    s.p.respond((r) => (r.url === `${SF}/sobjects/Contact` && r.method === 'post' ? json({ id: '003NEW' }) : undefined));
    s.p.respond((r) => (r.url === `${SF}/sobjects/OpportunityContactRole` && r.method === 'post' ? json({ id: '00KNEW' }) : undefined));
    const r = inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'new.person@other.example.net', firstName: 'New', lastName: 'Person', accountId: '001A', visitId: '006A', confirm: true }) as any;
    expect(r).toMatchObject({ action: 'contact_created', id: '003NEW' });
    expect(JSON.parse(writes(s).find((q) => q.url.endsWith('/sobjects/Contact'))!.body!)).toMatchObject({ AccountId: '001A', Greeting__c: 'Dear New:' });
    expect(JSON.parse(writes(s).find((q) => q.url.endsWith('/OpportunityContactRole'))!.body!)).toEqual({ OpportunityId: '006A', ContactId: '003NEW' });
  });

  it('links an existing contact to a visit instead of creating a duplicate', () => {
    const s = contactsSetup();
    s.p.respond((r) => (r.url === `${SF}/sobjects/OpportunityContactRole` && r.method === 'post' ? json({ id: '00KNEW' }) : undefined));
    const r = inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'official@court.example.lu', visitId: '006A', confirm: true }) as any;
    expect(r).toMatchObject({ action: 'linked', id: '003A' });
    expect(writes(s).map((q) => q.url.replace(SF, ''))).toEqual(['/sobjects/OpportunityContactRole']);
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'official@court.example.lu', confirm: true })).toThrow(/already exists as contact/);
  });

  it('never creates a duplicate of a lead or a colleague', () => {
    const s = contactsSetup();
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'attendee@example.com', organization: 'X', name: 'Max Roe', confirm: true })).toThrow(/already exists as lead/);
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'team@example.com', organization: 'X', name: 'Co Worker', confirm: true })).toThrow(/colleague/);
    expect(writes(s)).toHaveLength(0);
  });

  it('asks for the missing last name or company', () => {
    const s = contactsSetup();
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'info@other.example.net', organization: 'X', confirm: true })).toThrow(/last name/);
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'new.person@other.example.net', name: 'New Person', confirm: true })).toThrow(/company/);
    expect(() => inboxApi.addContactFromEmail(ctxOf(s), { programId: '701A', email: 'bad', confirm: true })).toThrow(/valid email/);
  });
});

describe('knowledge base', () => {
  it('finds the document id in links', () => {
    expect(documentId(KB_URL)).toBe('KBDOCUMENT1234567890');
    expect(documentId('KBDOCUMENT1234567890ABCDE')).toBe('KBDOCUMENT1234567890ABCDE');
    expect(documentId('https://example.com/x')).toBeNull();
  });

  it('reads text from tabs and tables', () => {
    const doc = { tabs: [
      { tabProperties: { title: 'Facts' }, documentTab: { body: { content: [{ paragraph: { elements: [{ textRun: { content: 'Line\n' } }] } }, { table: { tableRows: [{ tableCells: [{ content: [{ paragraph: { elements: [{ textRun: { content: 'A' } }] } }] }] }] } }] } }, childTabs: [] },
      { tabProperties: { title: 'More' }, documentTab: { body: { content: [{ paragraph: { elements: [{ textRun: { content: 'Other\n' } }] } }] } } },
    ] };
    expect(textFromDocument(doc)).toBe('## Facts\nLine\nA\t\n\n## More\nOther');
  });

  it('only keeps facts without personal data and writes them with a date', () => {
    expect(parseFacts('{"newFacts": ["The bus leaves at 8.", "Write to jane@example.com", "Passport C01X00T47 is needed", " "]}')).toEqual(['The bus leaves at 8.']);
    expect(appendix(['A', 'B'], '2027-03-01')).toBe('\n\nAdded from email replies (2027-03-01):\n• A\n• B\n');
    const p = learningPrompt('Question C01X00T47?', 'Answer', 'KB text');
    expect(p.prompt).toContain('[REDACTED]');
    expect(p.prompt).toContain('KB text');
  });

  it('adds facts only after confirmation and filters personal data', () => {
    const s = setup();
    s.p.respond((r) => (r.url.endsWith(':batchUpdate') ? json({}) : undefined));
    expect(() => inboxApi.addKnowledgeFacts(ctxOf(s), { programId: '701A', facts: ['The bus leaves at 8.'] })).toThrow(/confirm/);
    const r = inboxApi.addKnowledgeFacts(ctxOf(s), { programId: '701A', facts: ['The bus leaves at 8.', 'Mail jane@example.com'], confirm: true }) as any;
    expect(r.added).toBe(1);
    const write = s.p.requests.find((q) => q.url.endsWith(':batchUpdate'))!;
    expect(write.url).toContain('KBDOCUMENT1234567890');
    expect(JSON.parse(write.body!).requests[0].insertText.text).toContain('• The bus leaves at 8.');
    expect(write.body).not.toContain('jane@example.com');
  });

  it('proposes facts from a reply (nothing is written)', () => {
    const s = setup();
    const r = inboxApi.proposeKnowledgeFacts(ctxOf(s), { programId: '701A', question: 'When does the bus leave?', answer: 'At 8.' }) as any;
    expect(r.facts).toEqual(['The bus leaves at 8.']);
    expect(s.p.requests.some((q) => q.method === 'post' && q.url.includes('docs.googleapis'))).toBe(false);
  });
});

describe('trigger scan', () => {
  it('scans on its own, resumes via the stored cursor and keeps only ids in properties', () => {
    const many: Mail[] = Array.from({ length: 8 }, (_, i) => ({ id: `m${i + 1}`, thread: `t${i + 1}`, from: 'Max Roe <attendee@example.com>', subject: `S${i}`, body: 'Thanks.' }));
    const s = setup({ mails: many });
    s.p.userProps.set(PROP_INBOX.program, '701A');
    // a budget that fits one chunk only
    let t = 0;
    s.p.now = () => new Date(Date.UTC(2027, 0, 1) + (t += 40_000));
    const first = runTriggerScan(ctxOf(s), 100_000);
    expect(first.skipped).toBe(false);
    expect(first.messages).toBeGreaterThan(0);
    expect(first.done).toBe(false);
    expect(s.p.userProps.get(PROP_INBOX.cursor)).toBeTruthy();
    expect(s.p.userProps.get(PROP_INBOX.running)).toBeNull();
    const second = runTriggerScan(ctxOf(s), 10_000_000);
    expect(second.done).toBe(true);
    expect(s.p.userProps.get(PROP_INBOX.cursor)).toBeNull();
    expect(first.messages + second.messages).toBe(8);
    expect(s.drafts).toHaveLength(0);
    for (const k of s.p.userProps.keys()) expect(s.p.userProps.get(k)!).not.toContain('Thanks');
  });

  it('does not run twice at the same time', () => {
    const s = setup();
    s.p.userProps.set(PROP_INBOX.running, String(s.p.now().getTime()));
    expect(runTriggerScan(ctxOf(s)).skipped).toBe(true);
    expect(s.p.requests).toHaveLength(0);
    s.p.userProps.set(PROP_INBOX.running, String(s.p.now().getTime() - 20 * 60 * 1000));
    expect(runTriggerScan(ctxOf(s)).skipped).toBe(false);
  });

  it('creates drafts only, never sends', () => {
    const s = setup();
    s.p.userProps.set(PROP_INBOX.program, '701A');
    runTriggerScan(ctxOf(s));
    expect(s.drafts).toHaveLength(1);
    expect(s.p.requests.some((q) => /\/(messages|drafts)\/send/.test(q.url))).toBe(false);
  });
});
