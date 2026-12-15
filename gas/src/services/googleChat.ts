import { HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { parseMessage, parseMessageList, parseSpaceList } from '../core/teamChat';
import type { ChatMessage, ChatSpace } from '../core/teamChat';

/**
 * Google Chat REST v1 with the signed-in user's token (scopes chat.messages, chat.spaces.readonly; sender names come
 * from the Workspace directory, scope directory.readonly). Reads and posts as the user, no bot.
 */

type Json = Record<string, any>;

const CHAT = 'https://chat.googleapis.com/v1';

export class GoogleChat {
  private names = new Map<string, string>();

  constructor(private p: Platform) {}

  private call(method: 'get' | 'post', url: string, body?: unknown): Json {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status >= 400) throw new HttpError('Google Chat', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : {};
  }

  /** Spaces (not direct messages) the user belongs to. */
  spaces(): ChatSpace[] {
    const filter = encodeURIComponent('spaceType = "SPACE"');
    const out: ChatSpace[] = [];
    let token = '';
    for (let guard = 0; guard < 10; guard++) {
      const r = this.call('get', `${CHAT}/spaces?pageSize=200&filter=${filter}${token ? `&pageToken=${encodeURIComponent(token)}` : ''}`);
      out.push(...parseSpaceList(r));
      token = typeof r.nextPageToken === 'string' ? r.nextPageToken : '';
      if (!token) break;
    }
    return out;
  }

  space(name: string): ChatSpace {
    const r = this.call('get', `${CHAT}/${name}`);
    return parseSpaceList({ spaces: [r] })[0] ?? { id: name, name };
  }

  /** The newest messages of a space, oldest first. */
  messages(space: string, max = 50): ChatMessage[] {
    return parseMessageList(this.call('get', `${CHAT}/${space}/messages?pageSize=${max}&orderBy=${encodeURIComponent('createTime desc')}`));
  }

  /** Posts a message as the signed-in user. */
  post(space: string, text: string): ChatMessage | undefined {
    return parseMessage(this.call('post', `${CHAT}/${space}/messages`, { text }));
  }

  /** "users/123" of the signed-in user in that space ("" if it cannot be found). */
  myUserId(space: string): string {
    try { return String(this.call('get', `${CHAT}/${space}/members/users/me`).member?.name ?? ''); } catch { return ''; }
  }

  /** Display name of a Chat user ("users/123") from the Workspace directory; "" when unknown. Cached per request. */
  personName(userId: string): string {
    const cached = this.names.get(userId);
    if (cached !== undefined) return cached;
    let name = '';
    try {
      const id = userId.replace('users/', '');
      const r = this.call('get', `https://people.googleapis.com/v1/people/${encodeURIComponent(id)}?personFields=names&sources=DIRECTORY_SOURCE_TYPE_DOMAIN_PROFILE`);
      name = String((r.names as Json[] | undefined)?.[0]?.displayName ?? '');
    } catch { /* no directory access: the page shows "Team member" */ }
    this.names.set(userId, name);
    return name;
  }
}
