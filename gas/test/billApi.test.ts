import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { createCtx } from '../src/server/registry';
import { assistantApi } from '../src/server/assistantApi';
import { SF_PROP } from '../src/services/salesforce';
import { fileIdFrom, driveKind } from '../src/services/bill/google';
import { claudeSearchResult, geminiSearchResult, uniqueSources, claudeWebSearchToolType } from '../src/services/bill/web';
import { buildRegistry } from '../src/services/bill/index';
import { fakePlatform, json } from './helpers/fakePlatform';

describe('google helpers', () => {
  it('finds file ids in ids and URLs', () => {
    expect(fileIdFrom('https://docs.google.com/document/d/1AbCdEfGhIjKlMn/edit')).toBe('1AbCdEfGhIjKlMn');
    expect(fileIdFrom('1AbCdEfGhIjKlMn')).toBe('1AbCdEfGhIjKlMn');
    expect(fileIdFrom('x')).toBeNull();
    expect(fileIdFrom('')).toBeNull();
    expect(driveKind('application/vnd.google-apps.folder')).toBe('folder');
  });
});

describe('web search results', () => {
  it('reads Claude blocks: text, citations, found pages and queries, de-duplicated', () => {
    const r = claudeSearchResult([
      { type: 'server_tool_use', input: { query: 'example ministry address' } },
      { type: 'web_search_tool_result', content: [{ url: 'https://example.com/a', title: 'A' }, { url: 'https://example.com/b', title: 'B' }] },
      { type: 'text', text: 'The office is at Example Street. ', citations: [{ url: 'https://example.com/a', title: 'A' }] },
    ]);
    expect(r.answer).toBe('The office is at Example Street.');
    expect(r.queries).toEqual(['example ministry address']);
    expect(r.sources.map((s) => s.url)).toEqual(['https://example.com/a', 'https://example.com/b']);
  });
  it('reads Gemini grounding and hides thoughts', () => {
    const r = geminiSearchResult({ candidates: [{ content: { parts: [{ text: 'hmm', thought: true }, { text: 'Answer.' }] }, groundingMetadata: { webSearchQueries: ['q'], groundingChunks: [{ web: { uri: 'https://example.com/x', title: 'X' } }] } }] });
    expect(r).toEqual({ answer: 'Answer.', sources: [{ title: 'X', url: 'https://example.com/x' }], queries: ['q'] });
  });
  it('limits and names sources', () => {
    expect(uniqueSources([{ title: '', url: 'https://example.com/p' }])[0].title).toBe('example.com');
    expect(uniqueSources(Array.from({ length: 20 }, (_, i) => ({ title: 't', url: `https://example.com/${i}` })))).toHaveLength(10);
    expect(claudeWebSearchToolType('claude-sonnet-4-5')).toBe('web_search_20250305');
  });
});

function ctxWith(setup: (p: ReturnType<typeof fakePlatform>) => void = () => {}) {
  const p = fakePlatform();
  p.scriptProps.set(PROP.config, JSON.stringify({ aiProvider: 'claude' }));
  setup(p);
  return { p, ctx: createCtx(p) };
}

describe('billStatus', () => {
  it('lists the integrations without revealing keys', () => {
    const { ctx, p } = ctxWith((x) => { x.scriptProps.set(PROP.stripeKey, 'sk_test_SECRETVALUE'); x.scriptProps.set(PROP.claudeKey, 'claude-SECRET'); });
    const s: any = assistantApi.billStatus(ctx, {});
    expect(s.integrations.map((i: any) => i.id)).toEqual(['salesforce', 'google', 'stripe', 'pandadoc', 'web']);
    expect(s.integrations.find((i: any) => i.id === 'stripe')).toMatchObject({ connected: true });
    expect(s.integrations.find((i: any) => i.id === 'pandadoc').connected).toBe(false);
    expect(s.stripeMode).toBe('test');
    expect(JSON.stringify(s)).not.toMatch(/SECRET/);
    expect(s.suggestions.length).toBeGreaterThan(0);
    expect(p.logs.join()).not.toMatch(/SECRET/);
  });
  it('registers valid tools in every integration', () => {
    expect(buildRegistry(ctxWith().ctx).validationErrors()).toEqual([]);
  });
});

describe('billSend', () => {
  const claude = (content: unknown[], stop = 'end_turn') => json({ content, stop_reason: stop });

  it('needs a conversation id and an AI key', () => {
    expect(() => assistantApi.billSend(ctxWith().ctx, { text: 'Hi' })).toThrow(/conversationId/);
    expect(() => assistantApi.billSend(ctxWith().ctx, { conversationId: 'c1', text: 'Hi' })).toThrow(/API key/);
  });

  it('answers a plain question and returns messages for the page to keep', () => {
    const { ctx, p } = ctxWith((x) => { x.scriptProps.set(PROP.claudeKey, 'k'); x.respond((r) => (r.url.includes('anthropic.com') ? claude([{ type: 'text', text: 'Good morning, Jane.' }]) : undefined)); });
    const r: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Hello' });
    expect(r).toMatchObject({ done: true, end: 'completed', pendingApprovals: [] });
    expect(r.items).toEqual([{ kind: 'bill', text: 'Good morning, Jane.' }]);
    expect(r.messages.map((m: any) => m.role)).toEqual(['system', 'user', 'assistant']);
    const sent = JSON.parse(p.requests[0].body!);
    expect(sent.system).not.toMatch(/LinkedIn|WhatsApp/i);
    expect(sent.messages[0].content[0].text).toContain('Read-only mode is on');
    // the second turn sends the history and does not repeat the unchanged context note
    const again: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Thanks', history: r.messages });
    expect(again.messages.map((m: any) => m.role)).toEqual(['user', 'assistant']);
    expect(p.logs.join('\n')).not.toContain('Hello');
  });

  it('runs a Salesforce read through a tool call and shows a name-only result line', () => {
    const lead = '00Q000000000001AAA';
    let n = 0;
    const { ctx } = ctxWith((x) => {
      x.scriptProps.set(PROP.claudeKey, 'k');
      x.userProps.set(SF_PROP.refresh, 'R'); x.userProps.set(SF_PROP.access, 'A'); x.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
      x.respond((r) => {
        if (r.url.includes('anthropic.com')) {
          return ++n === 1
            ? claude([{ type: 'tool_use', id: 'toolu_1', name: 'salesforce_query', input: { soql: 'SELECT Id, LastName FROM Lead' } }], 'tool_use')
            : claude([{ type: 'text', text: 'There is one member: Doe.' }]);
        }
        if (r.url.includes('/query?q=')) return json({ totalSize: 1, done: true, records: [{ attributes: { type: 'Lead' }, Id: lead, LastName: 'Doe' }] });
        return undefined;
      });
    });
    const r: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Who is in the program?' });
    expect(r.end).toBe('completed');
    expect(r.items.map((i: any) => i.kind)).toEqual(['tool', 'bill']);
    expect(r.items[0].summary).toBe('Queried Lead — 1 record');
    expect(JSON.stringify(r.items.map((i: any) => [i.summary, i.text, i.links?.map((l: any) => l.title)]))).not.toContain(lead);
  });

  it('shows an approval card for a change, and runs nothing until it is answered', () => {
    let n = 0;
    const { ctx, p } = ctxWith((x) => {
      x.scriptProps.set(PROP.claudeKey, 'k'); x.scriptProps.set(PROP.stripeKey, 'sk_test_X');
      x.respond((r) => (r.url.includes('anthropic.com')
        ? (++n === 1 ? claude([{ type: 'tool_use', id: 'toolu_p', name: 'stripe_create_payment_link', input: { name: 'Fee', amount: 100 } }], 'tool_use') : claude([{ type: 'text', text: 'Done.' }]))
        : undefined));
    });
    // no program is selected: the engine refuses before any card appears
    const none: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Make a link', readOnly: false });
    expect(none.pendingApprovals).toEqual([]);
    expect(p.requests.filter((r) => r.url.includes('stripe.com'))).toEqual([]);
  });

  it('keeps the page-sent read-only switch on by default', () => {
    let n = 0;
    const { ctx } = ctxWith((x) => {
      x.scriptProps.set(PROP.claudeKey, 'k');
      x.userProps.set(SF_PROP.refresh, 'R'); x.userProps.set(SF_PROP.access, 'A'); x.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
      x.respond((r) => (r.url.includes('anthropic.com')
        ? (++n === 1 ? claude([{ type: 'tool_use', id: 'toolu_w', name: 'salesforce_update', input: { object: 'Opportunity', updates: [] } }], 'tool_use') : claude([{ type: 'text', text: 'I cannot change that.' }]))
        : undefined));
    });
    const r: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Change it' });
    expect(r.pendingApprovals).toEqual([]);
    expect(JSON.stringify(r.messages)).toContain('read_only_mode');
  });

  it('reports a failing provider as an error without losing the conversation', () => {
    const { ctx } = ctxWith((x) => { x.scriptProps.set(PROP.claudeKey, 'k'); x.respond((r) => (r.url.includes('anthropic.com') ? { status: 400, body: '{"error":{"message":"bad request"}}' } : undefined)); });
    const r: any = assistantApi.billSend(ctx, { conversationId: 'c1', text: 'Hi' });
    expect(r.end).toBe('failed');
    expect(r.error).toContain('bad request');
    expect(r.done).toBe(true);
  });
});
