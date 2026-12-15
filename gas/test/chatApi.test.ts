import { describe, expect, it } from 'vitest';
import { chatApi } from '../src/server/chatApi';
import { createCtx } from '../src/server/registry';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const CHAT = 'https://chat.googleapis.com/v1';

function setup(space = 'https://mail.google.com/chat/u/0/#chat/space/AAAA'): FakePlatform {
  const p = fakePlatform();
  p.scriptProps.set('config', JSON.stringify({ googleChatSpace: space }));
  p.respond((r) => (r.url.startsWith(`${CHAT}/spaces/AAAA/messages?`) ? json({ messages: [
    { name: 'spaces/AAAA/messages/2', text: 'Is the bus booked?', createTime: '2027-04-10T10:00:00.5Z', sender: { name: 'users/2', type: 'HUMAN' } },
    { name: 'spaces/AAAA/messages/1', text: 'Welcome', createTime: '2027-04-10T09:00:00Z', sender: { name: 'users/1', type: 'HUMAN' } },
    { name: 'spaces/AAAA/messages/3', text: 'Reminder sent', createTime: '2027-04-10T11:00:00Z', sender: { name: 'users/bot', type: 'BOT', displayName: 'Reminder' } },
  ] }) : undefined));
  p.respond((r) => (r.url === `${CHAT}/spaces/AAAA/members/users/me` ? json({ member: { name: 'users/1' } }) : undefined));
  p.respond((r) => (r.url === `${CHAT}/spaces/AAAA` ? json({ name: 'spaces/AAAA', displayName: 'Tour team' }) : undefined));
  p.respond((r) => (r.url.startsWith('https://people.googleapis.com/v1/people/2?') ? json({ names: [{ displayName: 'Max Roe' }] }) : undefined));
  p.respond((r) => (r.url === `${CHAT}/spaces/AAAA/messages` && r.method === 'post' ? json({ name: 'spaces/AAAA/messages/9', text: 'x', createTime: '2027-04-10T12:00:00Z' }) : undefined));
  p.respond((r) => (r.url.startsWith(`${CHAT}/spaces?`) ? json({ spaces: [{ name: 'spaces/AAAA', displayName: 'Tour team' }] }) : undefined));
  return p;
}

describe('listChatMessages', () => {
  it('reads the configured space, marks own messages and fills sender names from the directory', () => {
    const r = chatApi.listChatMessages(createCtx(setup()), {}) as any;
    expect(r.configured).toBe(true);
    expect(r.space).toBe('spaces/AAAA');
    expect(r.spaceTitle).toBe('Tour team');
    expect(r.spaceUrl).toBe('https://mail.google.com/chat/u/0/#chat/space/AAAA');
    expect(r.messages.map((m: any) => m.text)).toEqual(['Welcome', 'Is the bus booked?', 'Reminder sent']);
    expect(r.messages.map((m: any) => m.mine)).toEqual([true, false, false]);
    expect(r.messages.map((m: any) => m.senderName)).toEqual(['Team member', 'Max Roe', 'Reminder']);
  });

  it('answers "not configured" instead of failing', () => {
    const r = chatApi.listChatMessages(createCtx(setup('')), {}) as any;
    expect(r).toMatchObject({ configured: false, messages: [] });
    expect(r.hint).toMatch(/No team chat space/);
  });

  it('accepts a bare id as the setting', () => {
    expect((chatApi.listChatMessages(createCtx(setup('AAAA')), {}) as any).space).toBe('spaces/AAAA');
  });
});

describe('postToTeam', () => {
  it('posts the text as the user and logs no text', () => {
    const p = setup();
    const r = chatApi.postToTeam(createCtx(p), { text: '  Bus is booked  ' }) as any;
    expect(r).toEqual({ posted: true, id: 'spaces/AAAA/messages/9' });
    const post = p.requests.find((q) => q.method === 'post')!;
    expect(JSON.parse(post.body!)).toEqual({ text: 'Bus is booked' });
    expect(p.logs.join('\n')).not.toContain('Bus is booked');
  });

  it('has a clear error when no space is set', () => {
    const p = setup('');
    expect(() => chatApi.postToTeam(createCtx(p), { text: 'Hi' })).toThrow(/No team chat space is set up/);
    expect(p.requests).toHaveLength(0);
  });

  it('rejects empty and too long messages', () => {
    const ctx = createCtx(setup());
    expect(() => chatApi.postToTeam(ctx, { text: '   ' })).toThrow();
    expect(() => chatApi.postToTeam(ctx, { text: 'x'.repeat(4097) })).toThrow(/too long/);
  });
});

describe('listChatSpaces', () => {
  it('lists the spaces and the current one', () => {
    const r = chatApi.listChatSpaces(createCtx(setup()), {}) as any;
    expect(r).toEqual({ spaces: [{ id: 'spaces/AAAA', name: 'Tour team' }], current: 'spaces/AAAA' });
  });
});
