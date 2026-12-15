import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG, PROP } from '../src/core/config';
import { createAi, extractJson } from '../src/services/ai';
import { fakePlatform, json } from './helpers/fakePlatform';

describe('AI clients', () => {
  it('Gemini: sends the key as header, parts and image, returns the text', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.geminiKey, 'GKEY');
    p.respond((r) => (r.url.includes('generativelanguage.googleapis.com') ? json({ candidates: [{ content: { parts: [{ text: 'Hello' }] } }] }) : undefined));
    const ai = createAi(p, DEFAULT_CONFIG);
    expect(ai.isConfigured).toBe(true);
    expect(ai.generate({ prompt: 'Hi', system: 'Be brief', images: [{ mimeType: 'image/jpeg', base64: 'AAAA' }], json: true })).toBe('Hello');
    const req = p.requests[0];
    expect(req.headers!['x-api-key']).toBeUndefined();
    expect(req.headers!['x-goog-api-key']).toBe('GKEY');
    expect(req.url).not.toContain('GKEY');
    const body = JSON.parse(req.body!);
    expect(body.contents[0].parts[1].inlineData.data).toBe('AAAA');
    expect(body.generationConfig.responseMimeType).toBe('application/json');
  });

  it('Claude: messages API with image first', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.claudeKey, 'CKEY');
    p.respond((r) => (r.url === 'https://api.anthropic.com/v1/messages' ? json({ content: [{ type: 'text', text: 'Hi there' }] }) : undefined));
    const ai = createAi(p, { ...DEFAULT_CONFIG, aiProvider: 'claude' });
    expect(ai.generate({ prompt: 'Hi', images: [{ mimeType: 'image/jpeg', base64: 'BBBB' }] })).toBe('Hi there');
    const body = JSON.parse(p.requests[0].body!);
    expect(body.messages[0].content[0].type).toBe('image');
    expect(p.requests[0].headers!['x-api-key']).toBe('CKEY');
  });

  it('refuses without a key and reports API errors readably', () => {
    const p = fakePlatform();
    expect(() => createAi(p, DEFAULT_CONFIG).generate({ prompt: 'x' })).toThrow(/No Gemini API key/);
    p.scriptProps.set(PROP.geminiKey, 'K');
    p.respond(() => ({ status: 403, body: '{"error":{"message":"API key not valid"}}' }));
    expect(() => createAi(p, DEFAULT_CONFIG).generate({ prompt: 'x' })).toThrow(/API key not valid/);
  });

  it('extracts JSON from fenced or chatty answers', () => {
    expect(extractJson('```json\n{"a":1}\n```')).toEqual({ a: 1 });
    expect(extractJson('Sure! Here: [{"x":2}] done')).toEqual([{ x: 2 }]);
    expect(extractJson('no json here')).toBeNull();
  });
});
