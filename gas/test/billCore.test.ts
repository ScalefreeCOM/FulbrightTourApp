import { describe, expect, it } from 'vitest';
import { Mapping } from '../src/core/mapping';
import { SFIds, idsIn, replacingIds, scrubIds } from '../src/core/bill/recordIds';
import { approvalTitle, contextNote, formatToday, greeting, systemPrompt, BILL_VOICE } from '../src/core/bill/persona';
import { AUDIT_SUBJECT_PREFIX, auditDescription, auditSubject, auditTaskFields, isAuditSubject } from '../src/core/bill/audit';
import type { AuditEntry } from '../src/core/bill/audit';
import { answerAfterLastPrompt, chatTitle, displayItems, historySize, lastContextNote, newItems, repairHistory, sanitizeHistory, trimHistory, unresolvedCalls } from '../src/core/bill/conversation';
import type { ChatMessage } from '../src/core/bill/types';
import { SPECS, salesforceNotes } from '../src/core/bill/toolSpecs';

const user = (text: string): ChatMessage => ({ role: 'user', parts: [{ type: 'text', text }] });
const bill = (text: string): ChatMessage => ({ role: 'assistant', parts: [{ type: 'text', text }] });
const call = (id: string, name = 'salesforce_query'): ChatMessage => ({ role: 'assistant', parts: [{ type: 'toolCall', id, name, args: {} }] });
const result = (id: string, summary = 'Queried Lead — 2 records', isError = false): ChatMessage => ({ role: 'user', parts: [{ type: 'toolResult', id, content: '{}', isError, summary, links: [] }] });

describe('record ids in text', () => {
  const lead = '00Q000000000001AAA';
  const campaign = '701000000000001AAA';

  it('finds ids once, in order', () => {
    expect(idsIn(`see ${campaign}, then ${lead} and ${campaign} again`)).toEqual([campaign, lead]);
  });

  it('replaces ids with names or a plain word', () => {
    expect(replacingIds(`Updated ${lead}`, (id) => (id === lead ? '“Jane Doe”' : undefined))).toBe('Updated “Jane Doe”');
    expect(scrubIds(`Failed for ${lead} in ${campaign}`)).toBe('Failed for a member in a program');
    expect(scrubIds('A record 006000000000001AAA')).toContain('a host visit');
  });

  it('knows object types and compares 15/18 character ids', () => {
    expect(SFIds.objectType(lead)).toBe('Lead');
    expect(SFIds.same('701000000000001', campaign)).toBe(true);
    expect(SFIds.isValid("00Q000000000001' OR Id != '")).toBe(false);
  });
});

describe('persona', () => {
  it('words the approval title in Bill\'s voice', () => {
    expect(approvalTitle('update 3 host visits')).toBe('May I proceed to update 3 host visits?');
    expect(approvalTitle(' . ')).toBe('May I proceed?');
  });

  it('says whether changes are allowed and what is connected', () => {
    const base = { today: 'Monday, 1 June 2026', programName: 'Example Tour 2027', programId: '701000000000001AAA' };
    const ro = contextNote({ ...base, allowsChanges: false }, ['Salesforce']);
    expect(ro).toContain('Read-only mode is on');
    expect(ro).toContain('Example Tour 2027');
    expect(ro).toContain('Connected systems: Salesforce.');
    expect(contextNote({ ...base, allowsChanges: true }, [])).toContain('Changes are allowed');
    expect(contextNote({ today: 'x', allowsChanges: false }, [])).toContain('No program is selected');
    expect(contextNote({ today: 'x', allowsChanges: false }, [])).toContain('No systems are connected');
  });

  it('formats the date in the team time zone and greets by time of day', () => {
    expect(formatToday(new Date('2026-12-15T10:00:00Z'))).toBe('Tuesday, 15 December 2026');
    expect(greeting(9)).toMatch(/^Good morning/);
    expect(greeting(15)).toMatch(/^Good afternoon/);
    expect(greeting(21)).toMatch(/^Good evening/);
  });

  it('puts the integration notes into the system prompt and names no unsupported system', () => {
    const s = systemPrompt([{ displayName: 'Stripe', notes: 'Stripe notes' }, { displayName: 'Empty', notes: '' }]);
    expect(s).toContain('# Stripe\nStripe notes');
    expect(s).not.toContain('# Empty');
    expect(BILL_VOICE).not.toMatch(/LinkedIn|WhatsApp/i);
  });

  it('describes the org vocabulary from the mapping', () => {
    const notes = salesforceNotes(new Mapping());
    expect(notes).toContain('Closed Won');
    expect(notes).toContain(AUDIT_SUBJECT_PREFIX);
    expect(notes).not.toMatch(/passport number/i);
  });
});

describe('tool specs', () => {
  it('are valid, unique and never offer deletes, refunds or LinkedIn/WhatsApp tools', () => {
    const names = SPECS.map((s) => s.name);
    expect(new Set(names).size).toBe(names.length);
    for (const s of SPECS) {
      expect(s.name).toMatch(/^[a-z]+_[a-z_]+$/);
      expect(s.inputSchema.type).toBe('object');
      for (const r of s.inputSchema.required ?? []) expect(s.inputSchema.properties).toHaveProperty(r);
    }
    expect(names.join(' ')).not.toMatch(/delete|refund|void|charge|linkedin|whatsapp/i);
    expect(SPECS.filter((s) => s.kind === 'write').map((s) => s.name).sort()).toEqual(
      ['pandadoc_send', 'salesforce_create', 'salesforce_update', 'stripe_create_invoice', 'stripe_create_payment_link']);
  });
});

describe('audit trail', () => {
  const entry: AuditEntry = { kind: 'Prompt', text: 'Which host visits\nare open?', programId: '701000000000001AAA', chatId: 'chat-1', provider: 'Gemini', userName: 'jane.doe@example.com', date: '2026-06-01T10:00:00.000Z' };

  it('writes a one-line subject that is recognised as audit', () => {
    expect(auditSubject(entry)).toBe('Bill · Prompt: Which host visits');
    expect(isAuditSubject(auditSubject(entry))).toBe(true);
    expect(isAuditSubject('Send letters')).toBe(false);
    expect(auditSubject({ ...entry, text: 'x'.repeat(400) }).length).toBe(255);
    expect(auditSubject({ ...entry, kind: 'Answer', text: '' })).toBe('Bill · Answer');
  });

  it('adds actions, note, author and chat to the description and respects the Salesforce limit', () => {
    const d = auditDescription({ ...entry, kind: 'Answer', actions: ['salesforce_query: Queried Opportunity — 12 records'], note: 'The answer was cut off.' });
    expect(d).toContain('Actions:\n- salesforce_query: Queried Opportunity — 12 records');
    expect(d).toContain('Note: The answer was cut off.');
    expect(d).toContain('Answered for: jane.doe@example.com');
    expect(d).toContain('Chat: chat-1');
    const long = auditDescription({ ...entry, text: 'y'.repeat(40_000) });
    expect(long.length).toBeLessThanOrEqual(31_000);
    expect(long).toContain('shortened to fit Salesforce');
  });

  it('builds a completed Task on the program dated by the entry', () => {
    const f = auditTaskFields(entry, { completed: 'Completed', priority: 'Normal' });
    expect(f).toMatchObject({ WhatId: entry.programId, Status: 'Completed', Priority: 'Normal', ActivityDate: '2026-06-01' });
  });
});

describe('conversation', () => {
  it('shows user text, Bill\'s text and one line per resolved tool call; hides context notes and open calls', () => {
    const h: ChatMessage[] = [
      { role: 'system', parts: [{ type: 'text', text: 'Context' }] }, user('Hello'),
      { role: 'assistant', parts: [{ type: 'text', text: 'Certainly.' }, { type: 'toolCall', id: 'a', name: 'salesforce_query', args: {} }, { type: 'toolCall', id: 'b', name: 'salesforce_update', args: {} }] },
      result('a'),
    ];
    expect(displayItems(h)).toEqual([
      { kind: 'user', text: 'Hello' }, { kind: 'bill', text: 'Certainly.' },
      { kind: 'tool', name: 'salesforce_query', summary: 'Queried Lead — 2 records', links: [], isError: false },
    ]);
  });

  it('finds what the page has not seen yet', () => {
    const before = [user('Hi'), { role: 'assistant', parts: [{ type: 'text', text: 'One moment.' }, { type: 'toolCall', id: 'w', name: 'salesforce_update', args: {} }] } as ChatMessage];
    expect(newItems([user('Hi')], before.slice(1))).toEqual([{ kind: 'bill', text: 'One moment.' }]);
    expect(newItems(before, [result('w', 'Updated 1 Opportunity record')]).map((i) => i.kind)).toEqual(['tool']);
  });

  it('finds the open calls of the last assistant message', () => {
    expect(unresolvedCalls([user('x'), call('a')]).map((c) => c.id)).toEqual(['a']);
    expect(unresolvedCalls([user('x'), call('a'), result('a')])).toEqual([]);
    expect(unresolvedCalls([user('x'), call('a'), user('never mind')])).toEqual([]);
    expect(unresolvedCalls([])).toEqual([]);
  });

  it('closes calls that never got a result, except the trailing open one', () => {
    const fixed = repairHistory([user('x'), call('a'), user('y'), call('b')]);
    expect(fixed.map((m) => m.role)).toEqual(['user', 'assistant', 'user', 'user', 'assistant']);
    expect(JSON.stringify(fixed[2])).toContain('"id":"a"');
    expect(JSON.stringify(fixed[2])).toContain('Nothing was changed');
    expect(unresolvedCalls(fixed).map((c) => c.id)).toEqual(['b']);
  });

  it('drops results that belong to no call', () => {
    expect(repairHistory([user('x'), result('ghost')]).length).toBe(1);
  });

  it('trims the oldest exchanges, keeps calls with their results and starts at a user message', () => {
    const big = (n: number): ChatMessage[] => [user(`question ${n}`), call(`c${n}`), { role: 'user', parts: [{ type: 'toolResult', id: `c${n}`, content: 'z'.repeat(1000), isError: false, summary: 's' }] }, bill(`answer ${n}`)];
    const h = [0, 1, 2, 3, 4, 5, 6, 7].flatMap(big);
    const t = trimHistory(h, 3_000, 2, 100);
    expect(historySize(t)).toBeLessThanOrEqual(3_000);
    expect(t[0].role).toBe('user');
    expect(JSON.stringify(t)).toContain('question 7');
    expect(JSON.stringify(t)).not.toContain('question 0');
    const ids = t.flatMap((m) => m.parts.filter((p) => p.type === 'toolCall').map((p: any) => p.id));
    for (const id of ids) expect(JSON.stringify(t)).toContain(`"toolResult","id":"${id}"`);
    expect(trimHistory([user('a'), bill('b')], 12_000)).toHaveLength(2);
  });

  it('remembers the last context note and builds the answer for the audit trail', () => {
    const h: ChatMessage[] = [{ role: 'system', parts: [{ type: 'text', text: 'Note 1' }] }, user('Q'), call('a'), result('a', 'Queried Lead — 2 records'), bill('Two members.')];
    expect(lastContextNote(h)).toBe('Note 1');
    expect(answerAfterLastPrompt(h)).toEqual({ text: 'Two members.', actions: ['salesforce_query: Queried Lead — 2 records'] });
    expect(answerAfterLastPrompt([user('Q'), call('a'), result('a', 'Blocked', true)]).actions).toEqual(['salesforce_query: Blocked (failed)']);
  });

  it('titles a chat from its first line', () => {
    expect(chatTitle('')).toBe('New chat');
    expect(chatTitle('Short\nsecond')).toBe('Short');
    expect(chatTitle('w'.repeat(80)).length).toBe(60);
  });

  it('accepts only known message shapes from the page', () => {
    const clean = sanitizeHistory([
      { role: 'user', parts: [{ type: 'text', text: 'Hi' }, { type: 'evil', x: 1 }] },
      { role: 'root', parts: [{ type: 'text', text: 'no' }] }, 'junk', { role: 'assistant', parts: [] },
      { role: 'assistant', parts: [{ type: 'toolCall', id: 'a', name: 'salesforce_query', args: { soql: 'SELECT Id FROM Lead' } }] },
    ]);
    expect(clean).toHaveLength(2);
    expect(clean[0].parts).toEqual([{ type: 'text', text: 'Hi' }]);
    expect(sanitizeHistory('nope')).toEqual([]);
  });
});
