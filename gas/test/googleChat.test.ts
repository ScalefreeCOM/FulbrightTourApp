import { describe, expect, it } from 'vitest';
import { GoogleChat } from '../src/services/googleChat';
import { fakePlatform, json } from './helpers/fakePlatform';

const CHAT = 'https://chat.googleapis.com/v1';

describe('Google Chat REST', () => {
  it('lists the spaces (no direct messages), sorted', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.startsWith(`${CHAT}/spaces?`) ? json({ spaces: [{ name: 'spaces/B', displayName: 'Tours' }, { name: 'spaces/A', displayName: 'Alpha' }] }) : undefined));
    expect(new GoogleChat(p).spaces().map((s) => s.name)).toEqual(['Alpha', 'Tours']);
    expect(decodeURIComponent(p.requests[0].url)).toContain('filter=spaceType = "SPACE"');
    expect(p.requests[0].headers?.Authorization).toBe('Bearer google-test-token');
  });

  it('reads the newest messages, oldest first', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.startsWith(`${CHAT}/spaces/AAAA/messages?`) ? json({ messages: [
      { name: 'spaces/AAAA/messages/2', text: 'Later', createTime: '2027-04-10T10:00:00Z', sender: { name: 'users/1' } },
      { name: 'spaces/AAAA/messages/1', text: 'Earlier', createTime: '2027-04-10T09:00:00Z', sender: { name: 'users/1' } },
    ] }) : undefined));
    const m = new GoogleChat(p).messages('spaces/AAAA', 20);
    expect(m.map((x) => x.text)).toEqual(['Earlier', 'Later']);
    expect(decodeURIComponent(p.requests[0].url)).toContain('pageSize=20&orderBy=createTime desc');
  });

  it('posts as the user', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url === `${CHAT}/spaces/AAAA/messages` && r.method === 'post' ? json({ name: 'spaces/AAAA/messages/9', text: 'Hello team', createTime: '2027-04-10T10:00:00Z' }) : undefined));
    const m = new GoogleChat(p).post('spaces/AAAA', 'Hello team');
    expect(JSON.parse(p.requests[0].body!)).toEqual({ text: 'Hello team' });
    expect(m?.id).toBe('spaces/AAAA/messages/9');
  });

  it('finds the own user id and sender names from the directory, cached', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url === `${CHAT}/spaces/AAAA/members/users/me` ? json({ member: { name: 'users/7' } }) : undefined));
    p.respond((r) => (r.url.startsWith('https://people.googleapis.com/v1/people/42?') ? json({ names: [{ displayName: 'Jane Doe' }] }) : undefined));
    const c = new GoogleChat(p);
    expect(c.myUserId('spaces/AAAA')).toBe('users/7');
    expect(c.personName('users/42')).toBe('Jane Doe');
    expect(c.personName('users/42')).toBe('Jane Doe');
    expect(p.requests.filter((r) => r.url.includes('people.googleapis.com'))).toHaveLength(1);
    expect(p.requests.find((r) => r.url.includes('people.googleapis.com'))!.url).toContain('sources=DIRECTORY_SOURCE_TYPE_DOMAIN_PROFILE');
  });

  it('degrades when the directory or membership is not available', () => {
    const p = fakePlatform();
    p.respond(() => ({ status: 403, body: '{"error":{"message":"denied"}}' }));
    const c = new GoogleChat(p);
    expect(c.personName('users/1')).toBe('');
    expect(c.myUserId('spaces/A')).toBe('');
    expect(() => c.messages('spaces/A')).toThrow(/Google Chat error 403: denied/);
  });
});
