import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG, PROP } from '../src/core/config';
import type { ChatMessage, ToolSpec } from '../src/core/bill/types';
import { claudeBody, claudeMessages, claudeTurn, createChatProvider, FOREIGN_SIGNATURE, geminiBody, geminiContents, geminiTurn } from '../src/services/bill/providers';
import { fakePlatform, json } from './helpers/fakePlatform';

const tool: ToolSpec = { name: 'salesforce_query', description: 'Query', kind: 'read', inputSchema: { type: 'object', properties: { soql: { type: 'string' } }, required: ['soql'] } };
const history: ChatMessage[] = [
  { role: 'system', parts: [{ type: 'text', text: 'Context note' }] },
  { role: 'user', parts: [{ type: 'text', text: 'How many members?' }] },
  { role: 'assistant', parts: [{ type: 'text', text: 'Certainly.' }, { type: 'toolCall', id: 'toolu_1', name: 'salesforce_query', args: { soql: 'SELECT COUNT() FROM Lead' } }] },
  { role: 'user', parts: [{ type: 'toolResult', id: 'toolu_1', content: '{"totalSize":3}', isError: false, summary: 'Counted Lead — 3' }] },
];

describe('Claude tool calling', () => {
  it('builds Messages API requests with tool_use / tool_result and the context as app_context', () => {
    const body = claudeBody('claude-test', 'SYSTEM', history, [tool]);
    expect(body.system).toBe('SYSTEM');
    expect(body.tools).toEqual([{ name: 'salesforce_query', description: 'Query', input_schema: tool.inputSchema }]);
    expect(body.messages).toEqual([
      { role: 'user', content: [{ type: 'text', text: '<app_context>\nContext note\n</app_context>' }, { type: 'text', text: 'How many members?' }] },
      { role: 'assistant', content: [{ type: 'text', text: 'Certainly.' }, { type: 'tool_use', id: 'toolu_1', name: 'salesforce_query', input: { soql: 'SELECT COUNT() FROM Lead' } }] },
      { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_1', content: '{"totalSize":3}' }] },
    ]);
  });

  it('puts tool results before text in a merged user message and flags errors', () => {
    const msgs = claudeMessages([
      ...history.slice(1),
      { role: 'user', parts: [{ type: 'text', text: 'And hosts?' }] },
    ]);
    expect(msgs[2].content.map((b: any) => b.type)).toEqual(['tool_result', 'text']);
    const err = claudeMessages([history[2], { role: 'user', parts: [{ type: 'toolResult', id: 'toolu_1', content: '{"error":"x"}', isError: true }] }]);
    expect(err[1].content[0].is_error).toBe(true);
  });

  it('reads text, tool calls and the stop reason', () => {
    const t = claudeTurn({ content: [{ type: 'text', text: 'One moment.' }, { type: 'tool_use', id: 'toolu_2', name: 'salesforce_query', input: { soql: 'SELECT Id FROM Lead' } }], stop_reason: 'tool_use', usage: { input_tokens: 10, output_tokens: 5 } });
    expect(t.stop).toBe('toolCalls');
    expect(t.tokens).toBe(15);
    expect(t.parts).toEqual([{ type: 'text', text: 'One moment.' }, { type: 'toolCall', id: 'toolu_2', name: 'salesforce_query', args: { soql: 'SELECT Id FROM Lead' } }]);
    expect(claudeTurn({ content: [], stop_reason: 'max_tokens' }).stop).toBe('truncated');
    expect(claudeTurn({ content: [], stop_reason: 'refusal' }).stop).toBe('refused');
    expect(claudeTurn({ content: [{ type: 'text', text: 'Done.' }], stop_reason: 'end_turn' }).stop).toBe('done');
  });

  it('calls the API with the team key and retries a busy answer once', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.claudeKey, 'key-claude');
    let calls = 0;
    p.respond((r) => {
      if (!r.url.startsWith('https://api.anthropic.com/v1/messages')) return undefined;
      return ++calls === 1 ? { status: 529, body: '{"error":{"message":"overloaded"}}' } : json({ content: [{ type: 'text', text: 'Hello.' }], stop_reason: 'end_turn' });
    });
    const provider = createChatProvider(p, { ...DEFAULT_CONFIG, aiProvider: 'claude', claudeModel: 'claude-test' });
    const turn = provider.send('S', [{ role: 'user', parts: [{ type: 'text', text: 'Hi' }] }], [tool]);
    expect(turn.parts).toEqual([{ type: 'text', text: 'Hello.' }]);
    expect(calls).toBe(2);
    expect(p.requests[0].headers).toMatchObject({ 'x-api-key': 'key-claude', 'anthropic-version': '2023-06-01' });
    expect(JSON.parse(p.requests[0].body!).model).toBe('claude-test');
  });

  it('says so when no key is set, without naming one', () => {
    const p = fakePlatform();
    expect(() => createChatProvider(p, { ...DEFAULT_CONFIG, aiProvider: 'claude' }).send('S', [], [])).toThrow(/No Claude API key/);
  });
});

describe('Gemini tool calling', () => {
  it('builds functionCall / functionResponse contents with names from earlier calls', () => {
    const contents = geminiContents(history);
    expect(contents[0]).toEqual({ role: 'user', parts: [{ text: '<app_context>\nContext note\n</app_context>' }, { text: 'How many members?' }] });
    expect(contents[1].role).toBe('model');
    expect(contents[1].parts[1]).toEqual({ functionCall: { id: 'toolu_1', name: 'salesforce_query', args: { soql: 'SELECT COUNT() FROM Lead' } }, thoughtSignature: FOREIGN_SIGNATURE });
    expect(contents[2]).toEqual({ role: 'user', parts: [{ functionResponse: { id: 'toolu_1', name: 'salesforce_query', response: { totalSize: 3 } } }] });
  });

  it('replays the raw parts of a Gemini reply (thought signatures) unchanged', () => {
    const raw = [{ functionCall: { id: 'call_1', name: 'salesforce_query', args: {} }, thoughtSignature: 'SIG' }];
    const contents = geminiContents([{ role: 'user', parts: [{ type: 'text', text: 'Q' }] }, { role: 'assistant', parts: [{ type: 'toolCall', id: 'call_1', name: 'salesforce_query', args: {} }], raw }]);
    expect(contents[1]).toEqual({ role: 'model', parts: raw });
  });

  it('wraps errors and plain results in the response object', () => {
    const c = geminiContents([
      history[2], { role: 'user', parts: [{ type: 'toolResult', id: 'toolu_1', content: '{"error":"nope"}', isError: true }] },
    ]);
    expect(c[1].parts[0].functionResponse.response).toEqual({ error: { error: 'nope' } });
    const d = geminiContents([history[2], { role: 'user', parts: [{ type: 'toolResult', id: 'toolu_1', content: '[1,2]', isError: false }] }]);
    expect(d[1].parts[0].functionResponse.response).toEqual({ result: [1, 2] });
  });

  it('declares the tools with a JSON schema and the system instruction', () => {
    const b = geminiBody('SYSTEM', history, [tool]);
    expect(b.systemInstruction).toEqual({ parts: [{ text: 'SYSTEM' }] });
    expect(b.tools[0].functionDeclarations[0]).toEqual({ name: 'salesforce_query', description: 'Query', parametersJsonSchema: tool.inputSchema });
  });

  it('reads calls (adding ids), hides thought text and keeps the raw parts', () => {
    let n = 0;
    const t = geminiTurn({
      candidates: [{ finishReason: 'STOP', content: { parts: [{ text: 'thinking...', thought: true }, { text: 'One moment.' }, { functionCall: { name: 'salesforce_query', args: { soql: 'SELECT Id FROM Lead' } }, thoughtSignature: 'SIG' }] } }],
      usageMetadata: { totalTokenCount: 42 },
    }, () => `call_${++n}`);
    expect(t.stop).toBe('toolCalls');
    expect(t.tokens).toBe(42);
    expect(t.parts).toEqual([{ type: 'text', text: 'One moment.' }, { type: 'toolCall', id: 'call_1', name: 'salesforce_query', args: { soql: 'SELECT Id FROM Lead' } }]);
    expect(t.raw).toHaveLength(3);
    expect((t.raw![2] as any).functionCall.id).toBe('call_1');
    expect((t.raw![2] as any).thoughtSignature).toBe('SIG');
  });

  it('maps finish reasons and blocks', () => {
    const mk = (finishReason: string, parts: unknown[] = [{ text: 'x' }]) => geminiTurn({ candidates: [{ finishReason, content: { parts } }] }, () => 'id');
    expect(mk('STOP').stop).toBe('done');
    expect(mk('MAX_TOKENS').stop).toBe('truncated');
    expect(mk('SAFETY').stop).toBe('refused');
    expect(() => mk('MALFORMED_FUNCTION_CALL')).toThrow(/invalid tool call/);
    expect(geminiTurn({ promptFeedback: { blockReason: 'SAFETY' } }, () => 'id').stop).toBe('refused');
  });

  it('calls generateContent with the key in a header, never in the URL', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.geminiKey, 'key-gemini');
    p.respond((r) => (r.url.includes(':generateContent') ? json({ candidates: [{ finishReason: 'STOP', content: { parts: [{ text: 'Hello.' }] } }] }) : undefined));
    const turn = createChatProvider(p, { ...DEFAULT_CONFIG, aiProvider: 'gemini', geminiModel: 'gemini-test' }).send('S', [{ role: 'user', parts: [{ type: 'text', text: 'Hi' }] }], []);
    expect(turn.parts).toEqual([{ type: 'text', text: 'Hello.' }]);
    expect(p.requests[0].url).toBe('https://generativelanguage.googleapis.com/v1beta/models/gemini-test:generateContent');
    expect(p.requests[0].url).not.toContain('key-gemini');
    expect(p.requests[0].headers).toMatchObject({ 'x-goog-api-key': 'key-gemini' });
  });
});
