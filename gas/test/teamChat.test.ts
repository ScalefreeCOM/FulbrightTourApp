import { describe, expect, it } from 'vitest';
import { parseChatDate, parseMessage, parseMessageList, parseSpaceList, spaceName, webUrl } from '../src/core/teamChat';

describe('space names', () => {
  it('accepts ids, space names and Chat URLs', () => {
    expect(spaceName('spaces/AAAA')).toBe('spaces/AAAA');
    expect(spaceName('AAAA-b_c')).toBe('spaces/AAAA-b_c');
    expect(spaceName('https://mail.google.com/chat/u/0/#chat/space/AAAA')).toBe('spaces/AAAA');
    expect(spaceName('https://chat.google.com/room/AAAA?cls=7')).toBe('spaces/AAAA');
    expect(spaceName('  ')).toBe('');
    expect(spaceName('not an id!')).toBe('');
    expect(spaceName('https://chat.google.com/room/')).toBe('');
  });

  it('links to the web chat', () => {
    expect(webUrl('spaces/AAAA')).toBe('https://mail.google.com/chat/u/0/#chat/space/AAAA');
    expect(webUrl('')).toBe('');
  });
});

describe('messages and spaces', () => {
  it('reads dates with nanoseconds', () => {
    expect(parseChatDate('2027-04-10T09:30:00.123456789Z')).toBe('2027-04-10T09:30:00.123Z');
    expect(parseChatDate('2027-04-10T09:30:00Z')).toBe('2027-04-10T09:30:00.000Z');
    expect(parseChatDate('nope')).toBe('');
  });

  it('lists messages oldest first and marks bots', () => {
    const list = parseMessageList({ messages: [
      { name: 'spaces/A/messages/2', createTime: '2027-04-10T10:00:00Z', text: 'Second', sender: { name: 'users/2', type: 'BOT', displayName: 'Helper' } },
      { name: 'spaces/A/messages/1', createTime: '2027-04-10T09:00:00Z', argumentText: 'First', sender: { name: 'users/1', type: 'HUMAN' } },
      { text: 'no id' },
    ] });
    expect(list.map((m) => m.text)).toEqual(['First', 'Second']);
    expect(list[1]).toMatchObject({ isBot: true, senderName: 'Helper', senderId: 'users/2' });
    expect(parseMessage({})).toBeUndefined();
  });

  it('sorts spaces by name and falls back to the id', () => {
    expect(parseSpaceList({ spaces: [{ name: 'spaces/B', displayName: 'beta team' }, { name: 'spaces/A', displayName: 'Alpha' }, { name: 'spaces/C' }] }))
      .toEqual([{ id: 'spaces/A', name: 'Alpha' }, { id: 'spaces/B', name: 'beta team' }, { id: 'spaces/C', name: 'spaces/C' }]);
  });
});
