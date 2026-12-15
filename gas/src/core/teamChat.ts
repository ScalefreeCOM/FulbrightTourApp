/**
 * Team chat (Google Chat): pure parsing of the Chat REST answers and of the space setting. Port of TeamChat.swift.
 * The app posts and reads as the signed-in Google user, no bot.
 */

export interface ChatMessage {
  /** "spaces/…/messages/…" */
  id: string;
  /** "users/…" */
  senderId: string;
  senderName: string;
  text: string;
  /** ISO 8601 (UTC) */
  created: string;
  isBot: boolean;
}

export interface ChatSpace { id: string; name: string }

/** Chat messages are limited to 4096 characters. */
export const MAX_CHAT_TEXT = 4096;

/**
 * Accepts "spaces/AAAA", "AAAA" or a Google Chat URL (https://mail.google.com/chat/u/0/#chat/space/AAAA,
 * https://chat.google.com/room/AAAA). Returns "spaces/AAAA", or "" if nothing usable was entered.
 */
export function spaceName(input: string): string {
  const s = input.trim();
  if (!s) return '';
  for (const marker of ['/space/', '/room/', 'spaces/']) {
    const i = s.lastIndexOf(marker);
    if (i >= 0) {
      const id = s.slice(i + marker.length).match(/^[A-Za-z0-9_-]*/)![0];
      return id ? `spaces/${id}` : '';
    }
  }
  return /^[A-Za-z0-9_-]+$/.test(s) ? `spaces/${s}` : '';
}

export function webUrl(space: string): string {
  const id = space.replace('spaces/', '');
  return id ? `https://mail.google.com/chat/u/0/#chat/space/${id}` : '';
}

/** RFC 3339 (Google returns up to nanoseconds) → ISO 8601 with milliseconds; "" when unreadable. */
export function parseChatDate(s: string): string {
  const trimmed = s.replace(/(\.\d{3})\d+/, '$1');
  const d = new Date(trimmed);
  return Number.isNaN(d.getTime()) ? '' : d.toISOString();
}

type Json = Record<string, any>;

export function parseMessage(m: Json): ChatMessage | undefined {
  if (typeof m?.name !== 'string') return undefined;
  const sender = (m.sender as Json | undefined) ?? {};
  const text = typeof m.text === 'string' ? m.text : typeof m.argumentText === 'string' ? m.argumentText : '';
  return {
    id: m.name, senderId: typeof sender.name === 'string' ? sender.name : '', senderName: typeof sender.displayName === 'string' ? sender.displayName : '',
    text, created: typeof m.createTime === 'string' ? parseChatDate(m.createTime) : '', isBot: sender.type === 'BOT',
  };
}

/** A `spaces.messages.list` answer → messages, oldest first. */
export function parseMessageList(json: Json): ChatMessage[] {
  const out = ((json?.messages as Json[] | undefined) ?? []).map(parseMessage).filter((m): m is ChatMessage => m !== undefined);
  return out.sort((a, b) => (a.created < b.created ? -1 : a.created > b.created ? 1 : 0));
}

export function parseSpaceList(json: Json): ChatSpace[] {
  const out: ChatSpace[] = [];
  for (const s of (json?.spaces as Json[] | undefined) ?? []) {
    if (typeof s?.name !== 'string') continue;
    out.push({ id: s.name, name: typeof s.displayName === 'string' && s.displayName !== '' ? s.displayName : s.name });
  }
  return out.sort((a, b) => a.name.localeCompare(b.name, 'en', { sensitivity: 'base' }));
}
