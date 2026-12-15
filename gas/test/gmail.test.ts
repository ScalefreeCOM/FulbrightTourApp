import { describe, expect, it } from 'vitest';
import { Gmail, isRateLimit } from '../src/services/gmail';
import { base64Url, decodeBody, utf8Bytes } from '../src/core/inboxTriage';
import { fakePlatform, json } from './helpers/fakePlatform';

const BASE = 'https://gmail.googleapis.com/gmail/v1/users/me';

describe('Gmail REST', () => {
  it('lists message ids with the search query and page token', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.startsWith(`${BASE}/messages?`) ? json({ messages: [{ id: 'a' }, { id: 'b' }], nextPageToken: 'NEXT', resultSizeEstimate: 40 }) : undefined));
    const page = new Gmail(p).list('in:inbox newer_than:14d', 25, 'TOK');
    expect(page).toEqual({ ids: ['a', 'b'], nextPageToken: 'NEXT', estimate: 40 });
    const url = p.requests[0].url;
    expect(url).toContain('maxResults=25');
    expect(url).toContain(`q=${encodeURIComponent('in:inbox newer_than:14d')}`);
    expect(url).toContain('pageToken=TOK');
    expect(p.requests[0].headers?.Authorization).toBe('Bearer google-test-token');
  });

  it('pages through listAll up to the maximum', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes('pageToken=P2') ? json({ messages: [{ id: '3' }] }) : r.url.startsWith(`${BASE}/messages?`) ? json({ messages: [{ id: '1' }, { id: '2' }], nextPageToken: 'P2' }) : undefined));
    expect(new Gmail(p).listAll('q', 10)).toEqual(['1', '2', '3']);
    expect(new Gmail(p).listAll('q', 2)).toEqual(['1', '2']);
  });

  it('reads a full message and headers only', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes('/messages/m1?format=full')
      ? json({ id: 'm1', threadId: 't1', payload: { mimeType: 'text/plain', headers: [{ name: 'Subject', value: 'Hi' }], body: { data: base64Url(utf8Bytes('Body text')) } } })
      : r.url.includes('/messages/m1?format=metadata') ? json({ id: 'm1', payload: { headers: [{ name: 'From', value: 'a@example.com' }] } }) : undefined));
    const g = new Gmail(p);
    expect(g.get('m1')).toMatchObject({ subject: 'Hi', body: 'Body text', threadId: 't1' });
    expect(g.getHeaders('m1').from).toBe('a@example.com');
    expect(p.requests[1].url).toContain('metadataHeaders=From&metadataHeaders=To&metadataHeaders=Cc&metadataHeaders=Subject');
  });

  it('finds labels by name and creates missing ones once', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url === `${BASE}/labels` && r.method === 'get' ? json({ labels: [{ id: 'L1', name: 'Study Tour/Important' }] }) : undefined));
    p.respond((r) => (r.url === `${BASE}/labels` && r.method === 'post' ? json({ id: 'L2' }) : undefined));
    p.respond((r) => (r.url.endsWith('/modify') ? json({}) : undefined));
    const g = new Gmail(p);
    expect(g.labelId('Study Tour/Important')).toBe('L1');
    expect(g.labelId('Study Tour/Answered')).toBe('L2');
    expect(g.labelId('Study Tour/Answered')).toBe('L2');
    expect(p.requests.filter((r) => r.method === 'post')).toHaveLength(1);
    expect(JSON.parse(p.requests.find((r) => r.method === 'post')!.body!)).toMatchObject({ name: 'Study Tour/Answered' });
    g.addLabels('m1', ['Study Tour/Important'], true);
    expect(JSON.parse(p.requests.at(-1)!.body!)).toEqual({ addLabelIds: ['L1', 'STARRED'] });
    expect(p.requests.at(-1)!.url).toBe(`${BASE}/messages/m1/modify`);
  });

  it('creates a draft in the thread and never calls send', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url === `${BASE}/drafts` && r.method === 'post' ? json({ id: 'D1', message: { id: 'M9', threadId: 't1' } }) : undefined));
    const ref = new Gmail(p).createDraft('RAW', 't1');
    expect(ref).toEqual({ id: 'D1', messageId: 'M9', threadId: 't1' });
    expect(JSON.parse(p.requests[0].body!)).toEqual({ message: { raw: 'RAW', threadId: 't1' } });
    expect(p.requests.some((r) => r.url.includes('send'))).toBe(false);
    expect(Gmail.draftUrl('M9')).toBe('https://mail.google.com/mail/u/0/#drafts?compose=M9');
  });

  it('lists drafts, the profile address and the signature', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.startsWith(`${BASE}/drafts`) ? json({ drafts: [{ id: 'D1', message: { id: 'M1', threadId: 'T1' } }] }) : undefined));
    p.respond((r) => (r.url === `${BASE}/profile` ? json({ emailAddress: 'Jane.Doe@Example.com' }) : undefined));
    p.respond((r) => (r.url === `${BASE}/settings/sendAs` ? json({ sendAs: [{ isPrimary: true, signature: '<div>Jane Doe</div><div>Study Tours</div>' }] }) : undefined));
    const g = new Gmail(p);
    expect(g.listDrafts()).toEqual([{ id: 'D1', messageId: 'M1', threadId: 'T1' }]);
    expect(g.myAddress()).toBe('jane.doe@example.com');
    expect(g.signature()).toBe('Jane Doe\nStudy Tours');
    g.myAddress(); g.signature();
    expect(p.requests.filter((r) => r.url.endsWith('/profile'))).toHaveLength(1);
  });

  it('summarises a thread without bodies', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes('/threads/t1?format=minimal') ? json({ messages: [{ id: 'a', labelIds: ['INBOX'], internalDate: '100' }, { id: 'b', labelIds: ['SENT'], internalDate: '200' }] }) : undefined));
    expect(new Gmail(p).threadSummary('t1')).toEqual([{ id: 'a', labelIds: ['INBOX'], internalDate: 100 }, { id: 'b', labelIds: ['SENT'], internalDate: 200 }]);
  });

  it('retries on rate limits and then gives up with a readable error', () => {
    const p = fakePlatform();
    let calls = 0;
    p.respond((r) => (r.url.endsWith('/profile') && ++calls < 3 ? { status: 429, body: '{"error":{"message":"Too many requests"}}' } : undefined));
    p.respond((r) => (r.url.endsWith('/profile') ? json({ emailAddress: 'a@example.com' }) : undefined));
    expect(new Gmail(p).myAddress()).toBe('a@example.com');
    expect(calls).toBe(3);

    const q = fakePlatform();
    q.respond(() => ({ status: 403, body: '{"error":{"message":"Insufficient Permission"}}' }));
    expect(() => new Gmail(q).myAddress()).toThrow(/Gmail error 403: Insufficient Permission/);
    expect(q.requests).toHaveLength(1);
  });

  it('recognises rate limit answers', () => {
    expect(isRateLimit(429, '')).toBe(true);
    expect(isRateLimit(403, "Quota exceeded for quota metric 'Total Query Cost'")).toBe(true);
    expect(isRateLimit(403, 'Insufficient Permission')).toBe(false);
    expect(isRateLimit(500, 'rate limit')).toBe(false);
  });

  it('decodes bodies of other encodings', () => {
    expect(decodeBody(base64Url([0x4d, 0xfc, 0x6c]))).toBe('Mül');
  });
});
