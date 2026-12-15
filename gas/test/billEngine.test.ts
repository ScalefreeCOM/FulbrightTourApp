import { describe, expect, it } from 'vitest';
import { AppError } from '../src/platform';
import type { ActionPlan, ApprovalDecision, ChatMessage, ChatTurn, RecordTarget } from '../src/core/bill/types';
import { ChatEngine, argumentProblem } from '../src/services/bill/engine';
import type { EngineResult } from '../src/services/bill/engine';
import { ToolRegistry, redact, sanitizeText } from '../src/services/bill/tools';
import type { AssistantTool, Integration } from '../src/services/bill/tools';
import type { ChatProvider } from '../src/services/bill/providers';
import { fakePlatform } from './helpers/fakePlatform';

const scope = { programId: '701000000000001AAA', programName: 'Example Tour 2027' };
const user = (text: string): ChatMessage => ({ role: 'user', parts: [{ type: 'text', text }] });

/** A provider that answers from a script, recording what it was sent. */
function scripted(turns: ChatTurn[]): ChatProvider & { sent: ChatMessage[][] } {
  const sent: ChatMessage[][] = [];
  let i = 0;
  return { name: 'Scripted', sent, send(_s, messages) { sent.push(JSON.parse(JSON.stringify(messages))); const t = turns[i++]; if (!t) throw new AppError('script exhausted'); return t; } };
}
const say = (text: string): ChatTurn => ({ parts: [{ type: 'text', text }], stop: 'done', tokens: 1 });
const callTurn = (...calls: { id: string; name: string; args?: unknown }[]): ChatTurn =>
  ({ parts: calls.map((c) => ({ type: 'toolCall' as const, id: c.id, name: c.name, args: c.args ?? {} })), stop: 'toolCalls', tokens: 1 });

interface Probe { ran: string[]; planned: string[]; violations: string[]; rows: number }

function setup(opts: { readOnly?: boolean; turns: ChatTurn[]; scope?: typeof scope | null; connected?: boolean; maxRounds?: number; budgetMs?: number; probe?: Partial<Probe> }) {
  const platform = fakePlatform();
  const probe: Probe = { ran: [], planned: [], violations: [], rows: 1, ...opts.probe };
  const read: AssistantTool = {
    spec: { name: 'demo_lookup', description: 'd', kind: 'read', inputSchema: { type: 'object', properties: { q: { type: 'string' } }, required: ['q'] } },
    run(args) { probe.ran.push(`lookup:${args.q}`); return { content: { note: 'Passport C01X00T47 is noted', plain: 'C01X00T47' }, summary: 'Looked up 00Q000000000001AAA', links: [{ title: 'Lead 00Q000000000001AAA', url: 'https://example.com/x' }] }; },
  };
  const write: AssistantTool = {
    spec: { name: 'demo_change', description: 'd', kind: 'write', inputSchema: { type: 'object', properties: { what: { type: 'string' } }, required: ['what'] } },
    plan(args): ActionPlan {
      probe.planned.push(args.what);
      return {
        title: `May I proceed to change ${args.what}?`, warnings: [], payload: { what: args.what },
        rows: Array.from({ length: probe.rows }, (_, i) => ({ object: 'Opportunity', record: `Example Ministry ${i}`, field: 'StageName', old: 'Proposal', new: 'Closed Won' })),
        targets: [{ kind: 'existing', system: 'demo', object: 'Opportunity', id: '006000000000001AAA' }],
      };
    },
    run(_args, plan) { probe.ran.push(`change:${plan!.payload.what}`); return { content: { ok: true }, summary: 'Changed 1 Opportunity record' }; },
  };
  const integration: Integration = {
    id: 'demo', displayName: 'Demo', get isConnected() { return opts.connected !== false; }, systemNotes: '', tools: [read, write],
    scopeViolations: (targets: RecordTarget[]) => probe.violations.length ? probe.violations : targets.flatMap(() => []),
  };
  const provider = scripted(opts.turns);
  const engine = (readOnly = opts.readOnly ?? false) => new ChatEngine({
    platform, provider, registry: new ToolRegistry([integration]), system: 'SYSTEM', scope: opts.scope === undefined ? scope : opts.scope, readOnly,
    maxRounds: opts.maxRounds, budgetMs: opts.budgetMs,
  });
  return { platform, probe, provider, engine, registry: new ToolRegistry([integration]) };
}

const run = (e: ChatEngine, history: ChatMessage[], text: string, decisions: ApprovalDecision[] = []): EngineResult =>
  e.run({ history, text, contextNote: 'NOTE', decisions });

const results = (r: EngineResult) => r.messages.flatMap((m) => m.parts).filter((p) => p.type === 'toolResult') as any[];

describe('chat engine: reading', () => {
  it('adds the context note and the user text, runs a read tool and answers', () => {
    const s = setup({ turns: [callTurn({ id: 'c1', name: 'demo_lookup', args: { q: 'jane' } }), say('Certainly. Done.')] });
    const r = run(s.engine(), [], 'Look up Jane Doe');
    expect(r.end).toBe('completed');
    expect(r.messages.map((m) => m.role)).toEqual(['system', 'user', 'assistant', 'user', 'assistant']);
    expect(s.probe.ran).toEqual(['lookup:jane']);
    // the second request carries the first result
    expect(JSON.stringify(s.provider.sent[1])).toContain('toolResult');
  });

  it('masks passport-like text in results, keeps single tokens and scrubs ids from what the user sees', () => {
    const s = setup({ turns: [callTurn({ id: 'c1', name: 'demo_lookup', args: { q: 'x' } }), say('ok')] });
    const r = run(s.engine(), [], 'Go');
    const part = results(r)[0];
    const content = JSON.parse(part.content);
    expect(content.note).toBe('Passport [REDACTED] is noted');
    expect(content.plain).toBe('C01X00T47'); // a single token is not masked: ids and links must survive
    expect(part.summary).toBe('Looked up a member');
    expect(part.links[0].title).toBe('Lead a member');
  });

  it('answers unknown tools, bad arguments and disconnected systems without running anything', () => {
    const s = setup({ turns: [callTurn({ id: 'a', name: 'nope_tool' }, { id: 'b', name: 'demo_lookup', args: {} }), say('ok')] });
    const r = run(s.engine(), [], 'Go');
    expect(results(r).map((x) => x.isError)).toEqual([true, true]);
    expect(results(r)[1].content).toContain('Missing required argument');
    expect(s.probe.ran).toEqual([]);
    const d = setup({ connected: false, turns: [callTurn({ id: 'a', name: 'demo_lookup', args: { q: 'x' } }), say('ok')] });
    expect(results(run(d.engine(), [], 'Go'))[0].content).toContain('Demo is not connected');
    expect(d.probe.ran).toEqual([]);
  });

  it('turns tool failures into results, never leaking unexpected error details', () => {
    const s = setup({ turns: [callTurn({ id: 'a', name: 'demo_lookup', args: { q: 'x' } }), say('ok')] });
    s.registry.tool('demo_lookup')!.run = () => { throw new TypeError('secret detail Jane Doe'); };
    const r = run(s.engine(), [], 'Go');
    expect(results(r)[0].content).toContain('failed unexpectedly');
    expect(results(r)[0].content).not.toContain('Jane');
    expect(s.platform.logs.join('\n')).not.toContain('Jane');
  });

  it('stops at the round limit and at the time budget, leaving a valid history', () => {
    const loop = Array.from({ length: 5 }, (_, i) => callTurn({ id: `c${i}`, name: 'demo_lookup', args: { q: 'x' } }));
    const a = run(setup({ turns: loop, maxRounds: 3 }).engine(), [], 'Go');
    expect(a.end).toBe('roundLimit');
    expect(a.messages.at(-1)!.parts[0].type).toBe('toolResult');
    const s = setup({ turns: [callTurn({ id: 'c0', name: 'demo_lookup', args: { q: 'x' } }), say('late')], budgetMs: 1000 });
    const p = s.platform;
    s.registry.tool('demo_lookup')!.run = () => { p.clock.value = new Date(p.clock.value.getTime() + 5000); return { content: {}, summary: 's' }; };
    const b = run(s.engine(), [], 'Go');
    expect(b.end).toBe('timeLimit');
    expect(s.provider.sent).toHaveLength(1);
    // continuing with no text picks up from the results
    const s2 = setup({ turns: [say('Finished.')] });
    const c = run(s2.engine(), b.messages, '');
    expect(c.end).toBe('completed');
  });

  it('keeps only the text of a cut-off reply and reports provider errors with the progress made', () => {
    const t = setup({ turns: [{ parts: [{ type: 'text', text: 'Partly' }, { type: 'toolCall', id: 'x', name: 'demo_lookup', args: {} }], stop: 'truncated', tokens: 1 }] });
    const r = run(t.engine(), [], 'Go');
    expect(r.end).toBe('truncated');
    expect(r.messages.at(-1)!.parts).toEqual([{ type: 'text', text: 'Partly' }]);
    const f = setup({ turns: [] });
    const failed = run(f.engine(), [], 'Go');
    expect(failed.end).toBe('failed');
    expect(failed.error).toBe('script exhausted');
    expect(failed.messages.map((m) => m.role)).toEqual(['system', 'user']);
  });

  it('only adds a new context note when asked to (the caller compares with the last one)', () => {
    const s = setup({ turns: [say('ok')] });
    const r = s.engine().run({ history: [], text: 'Hi', contextNote: 'NOTE', lastContextNote: 'NOTE', decisions: [] });
    expect(r.messages.map((m) => m.role)).toEqual(['user', 'assistant']);
  });
});

describe('chat engine: changes', () => {
  const change = (id = 'w1', what = 'stage') => callTurn({ id, name: 'demo_change', args: { what } });

  it('blocks every change in read-only mode, without planning it', () => {
    const s = setup({ readOnly: true, turns: [change(), say('ok')] });
    const r = run(s.engine(), [], 'Change it');
    expect(r.pending).toEqual([]);
    expect(results(r)[0].content).toContain('read_only_mode');
    expect(s.probe.planned).toEqual([]);
    expect(s.probe.ran).toEqual([]);
  });

  it('asks for approval first: nothing runs, the history keeps the open call, the card says what changes', () => {
    const s = setup({ turns: [change()] });
    const r = run(s.engine(), [], 'Change it');
    expect(r.end).toBe('approval');
    expect(r.pending).toHaveLength(1);
    expect(r.pending[0]).toMatchObject({ id: 'w1', tool: 'demo_change', title: 'May I proceed to change stage?' });
    expect(r.pending[0].rows[0]).toMatchObject({ field: 'StageName', old: 'Proposal', new: 'Closed Won' });
    expect(r.pending[0].planHash).toBeTruthy();
    expect(s.probe.ran).toEqual([]);
    expect(r.messages.at(-1)!.role).toBe('assistant');
  });

  it('runs an approved change exactly once and lets the model answer', () => {
    const s = setup({ turns: [change(), say('The visit is confirmed.')] });
    const first = run(s.engine(), [], 'Change it');
    const history = [...first.messages];
    const card = first.pending[0];
    const second = run(s.engine(), history, '', [{ id: card.id, decision: 'approved', planHash: card.planHash }]);
    expect(second.end).toBe('completed');
    expect(s.probe.ran).toEqual(['change:stage']);
    expect(results(second)[0].summary).toBe('Changed 1 Opportunity record');
    expect(JSON.stringify(s.provider.sent[1])).toContain('toolResult');
  });

  it('tells the model a rejected change was declined and runs nothing', () => {
    const s = setup({ turns: [change(), say('Understood.')] });
    const first = run(s.engine(), [], 'Change it');
    const second = run(s.engine(), [...first.messages], '', [{ id: 'w1', decision: 'rejected' }]);
    expect(s.probe.ran).toEqual([]);
    expect(results(second)[0].content).toContain('rejected_by_user');
    expect(results(second)[0].isError).toBe(false);
  });

  it('refuses an approval for a plan that is not the one the user saw', () => {
    const s = setup({ turns: [change(), say('ok')] });
    const first = run(s.engine(), [], 'Change it');
    s.probe.rows = 2; // the data changed between the card and the approval
    const second = run(s.engine(), [...first.messages], '', [{ id: 'w1', decision: 'approved', planHash: first.pending[0].planHash }]);
    expect(s.probe.ran).toEqual([]);
    expect(results(second)[0].content).toContain('plan_changed');
    const third = setup({ turns: [change(), say('ok')] });
    const f3 = run(third.engine(), [], 'Change it');
    const bad = run(third.engine(), [...f3.messages], '', [{ id: 'w1', decision: 'approved', planHash: 'forged' }]);
    expect(third.probe.ran).toEqual([]);
    expect(results(bad)[0].content).toContain('plan_changed');
    const none = run(setup({ turns: [change(), say('ok')] }).engine(), [...f3.messages], '', [{ id: 'w1', decision: 'approved' }]);
    expect(results(none)[0].content).toContain('plan_changed');
  });

  it('does not run an approved change when read-only was switched on meanwhile', () => {
    const s = setup({ turns: [change(), say('ok')] });
    const first = run(s.engine(false), [], 'Change it');
    const second = run(s.engine(true), [...first.messages], '', [{ id: 'w1', decision: 'approved', planHash: first.pending[0].planHash }]);
    expect(s.probe.ran).toEqual([]);
    expect(results(second)[0].content).toContain('read_only_mode');
  });

  it('blocks changes outside the selected program, before the user is asked', () => {
    const s = setup({ turns: [change(), say('ok')], probe: { violations: ['Opportunity 006000000000001AAA does not belong to the selected program'] } });
    const r = run(s.engine(), [], 'Change it');
    expect(r.pending).toEqual([]);
    expect(s.probe.ran).toEqual([]);
    const c = results(r)[0].content;
    expect(c).toContain('outside_selected_program');
    expect(c).toContain('Example Tour 2027');
    expect(results(r)[0].summary).toBe('Blocked: outside the selected program (1 record)');
    expect(results(r)[0].content).not.toMatch(/Opportunity 006/); // ids stay out of the chat text
  });

  it('allows no changes at all without a selected program, or for a target of a disconnected system', () => {
    const s = setup({ turns: [change(), say('ok')], scope: null });
    const r = run(s.engine(), [], 'Change it');
    expect(results(r)[0].content).toContain('No program is selected');
    const reg = new ToolRegistry([{ id: 'demo', displayName: 'Demo', isConnected: false, systemNotes: '', tools: [], scopeViolations: () => [] }]);
    const plan: ActionPlan = { title: 't', rows: [], warnings: [], payload: null, targets: [{ kind: 'new', system: 'demo', object: 'x', fields: {} }] };
    expect(reg.scopeViolations(plan, scope)[0]).toContain('not connected');
    expect(reg.scopeViolations({ ...plan, targets: [] }, scope)[0]).toContain('does not say which records');
  });

  it('treats an unanswered card as not decided when the user writes on', () => {
    const s = setup({ turns: [change(), say('Of course.')] });
    const first = run(s.engine(), [], 'Change it');
    const second = run(s.engine(), [...first.messages], 'Never mind, what else?');
    expect(s.probe.ran).toEqual([]);
    expect(results(second)[0].content).toContain('not_decided');
    expect(second.messages.map((m) => m.role)).toEqual(['user', 'system', 'user', 'assistant']);
  });

  it('keeps cards open and runs nothing while a decision is missing (all or nothing)', () => {
    const s = setup({ turns: [callTurn({ id: 'r', name: 'demo_lookup', args: { q: 'a' } }, { id: 'w1', name: 'demo_change', args: { what: 'a' } }, { id: 'w2', name: 'demo_change', args: { what: 'b' } })] });
    const first = run(s.engine(), [], 'Go');
    expect(first.pending.map((p) => p.id)).toEqual(['w1', 'w2']);
    const partial = run(s.engine(), [...first.messages], '', [{ id: 'w1', decision: 'approved', planHash: first.pending[0].planHash }]);
    expect(partial.pending.map((p) => p.id)).toEqual(['w2']);
    expect(partial.messages).toEqual([]);
    expect(s.probe.ran).toEqual([]);
  });

  it('logs tool names and counts only', () => {
    const s = setup({ turns: [callTurn({ id: 'a', name: 'demo_lookup', args: { q: 'Jane Doe' } }), say('ok')] });
    run(s.engine(), [], 'Where is Jane Doe?');
    const log = s.platform.logs.join('\n');
    expect(log).toContain('demo_lookup');
    expect(log).not.toContain('Jane');
  });
});

describe('helpers', () => {
  it('masks long tokens with several digits', () => {
    expect(redact('Passport C01X00T47, tel +49 170 1234567, IBAN DE89370400440532013000')).toBe('Passport [REDACTED], tel +49 170 [REDACTED], IBAN [REDACTED]');
    expect(redact('Room 12, 3 people')).toBe('Room 12, 3 people');
  });

  it('only sanitizes free text', () => {
    expect(sanitizeText({ a: 'C01X00T47', b: ['note C01X00T47 here'], c: 5 }, redact)).toEqual({ a: 'C01X00T47', b: ['note [REDACTED] here'], c: 5 });
  });

  it('checks required arguments', () => {
    expect(argumentProblem({ a: 1 }, { required: ['a'] })).toBeNull();
    expect(argumentProblem({}, { required: ['a'] })).toMatchObject({ error: expect.stringContaining('a') });
    expect(argumentProblem('text', {})).toMatchObject({ error: expect.stringContaining('JSON object') });
  });

  it('validates tool definitions', () => {
    const bad: Integration = { id: 'x', displayName: 'X', isConnected: true, systemNotes: '', scopeViolations: () => [], tools: [
      { spec: { name: 'y_tool', description: '', kind: 'write', inputSchema: { type: 'object' } }, run: () => ({ content: {}, summary: '' }) },
      { spec: { name: 'x tool', description: '', kind: 'read', inputSchema: { type: 'object' } }, run: () => ({ content: {}, summary: '' }) },
    ] };
    const errs = new ToolRegistry([bad]).validationErrors().join('|');
    expect(errs).toContain('should start with x_');
    expect(errs).toContain('write tool without a plan');
    expect(errs).toContain('invalid tool name');
  });
});
