import { HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { parseGmailMessage, stripHtml } from '../core/inboxTriage';
import type { MailMessage } from '../core/inboxTriage';

/**
 * Gmail REST v1 with the signed-in user's token (scope gmail.modify: read, label, create drafts). The app never sends
 * mail from here; replies are only ever created as Gmail drafts. Texts of mails are never logged.
 */

type Json = Record<string, any>;

const BASE = 'https://gmail.googleapis.com/gmail/v1/users/me';

/** Gmail's per-minute quota answers 429 or 403 with a "rate limit" / "quota" text. */
export function isRateLimit(status: number, body: string): boolean {
  return status === 429 || (status === 403 && /rate limit|quota|too many/i.test(body));
}

export interface DraftRef { id: string; messageId: string; threadId: string }

export class Gmail {
  private labelCache = new Map<string, string>();
  private labelsLoaded = false;
  private ownAddress?: string;
  private signatureCache?: string;

  constructor(private p: Platform) {}

  private call(method: 'get' | 'post' | 'put' | 'delete', path: string, body?: unknown): Json | null {
    for (let attempt = 0; ; attempt++) {
      const r = this.p.http({
        url: path.startsWith('https://') ? path : BASE + path, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
        ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
      });
      if (r.status >= 400) {
        if (isRateLimit(r.status, r.body) && attempt < 3) { this.p.sleep(2000 * (attempt + 1)); continue; }
        throw new HttpError('Gmail', r.status, readableError(r.body));
      }
      return r.body ? (JSON.parse(r.body) as Json) : null;
    }
  }

  static q(s: string): string { return encodeURIComponent(s); }

  /** Message ids matching a Gmail search, newest first, one page. */
  list(query: string, maxResults: number, pageToken = ''): { ids: string[]; nextPageToken: string; estimate: number } {
    const r = this.call('get', `/messages?maxResults=${maxResults}&q=${Gmail.q(query)}${pageToken ? `&pageToken=${Gmail.q(pageToken)}` : ''}`)!;
    return {
      ids: ((r.messages as Json[] | undefined) ?? []).map((m) => String(m.id)),
      nextPageToken: typeof r.nextPageToken === 'string' ? r.nextPageToken : '',
      estimate: typeof r.resultSizeEstimate === 'number' ? r.resultSizeEstimate : 0,
    };
  }

  /** Up to `max` ids over several pages. */
  listAll(query: string, max: number): string[] {
    const ids: string[] = [];
    let token = '';
    for (let guard = 0; guard < 50 && ids.length < max; guard++) {
      const page = this.list(query, Math.min(500, max - ids.length), token);
      ids.push(...page.ids);
      token = page.nextPageToken;
      if (!token) break;
    }
    return ids;
  }

  /** The complete message (body as text). */
  get(id: string): MailMessage {
    return parseGmailMessage(this.call('get', `/messages/${encodeURIComponent(id)}?format=full`)!);
  }

  /** Headers only (From, To, Cc, Subject, date): to see who was involved without reading the mails. */
  getHeaders(id: string): MailMessage {
    const fields = ['From', 'To', 'Cc', 'Subject'].map((h) => `metadataHeaders=${h}`).join('&');
    return parseGmailMessage(this.call('get', `/messages/${encodeURIComponent(id)}?format=metadata&${fields}`)!);
  }

  /** The messages of a thread without bodies (ids, labels, time): to see whether the user answered. */
  threadSummary(threadId: string): { id: string; labelIds: string[]; internalDate: number }[] {
    const r = this.call('get', `/threads/${encodeURIComponent(threadId)}?format=minimal`)!;
    return ((r.messages as Json[] | undefined) ?? []).map((m) => ({
      id: String(m.id), labelIds: Array.isArray(m.labelIds) ? (m.labelIds as string[]) : [], internalDate: Number(m.internalDate ?? 0),
    }));
  }

  /** Address of the signed-in mailbox (excluded from reply CCs). */
  myAddress(): string {
    return (this.ownAddress ??= String(this.call('get', '/profile')?.emailAddress ?? '').toLowerCase());
  }

  /** The user's Gmail signature (default send-as address) as plain text; "" if none. */
  signature(): string {
    if (this.signatureCache !== undefined) return this.signatureCache;
    const all = ((this.call('get', '/settings/sendAs')?.sendAs as Json[] | undefined) ?? []);
    const main = all.find((s) => s.isDefault === true) ?? all.find((s) => s.isPrimary === true) ?? all[0];
    return (this.signatureCache = stripHtml(typeof main?.signature === 'string' ? main.signature : ''));
  }

  /** Id of a label by name; created when it does not exist yet. */
  labelId(name: string): string {
    if (!this.labelsLoaded) {
      this.labelsLoaded = true;
      for (const l of ((this.call('get', '/labels')?.labels as Json[] | undefined) ?? [])) {
        if (typeof l.name === 'string' && typeof l.id === 'string') this.labelCache.set(l.name, l.id);
      }
    }
    const known = this.labelCache.get(name);
    if (known) return known;
    const created = this.call('post', '/labels', { name, labelListVisibility: 'labelShow', messageListVisibility: 'show' })!;
    const id = String(created.id ?? '');
    this.labelCache.set(name, id);
    return id;
  }

  addLabels(messageId: string, names: string[], star = false): void {
    const ids = names.filter(Boolean).map((n) => this.labelId(n));
    if (star) ids.push('STARRED');
    if (ids.length === 0) return;
    this.call('post', `/messages/${encodeURIComponent(messageId)}/modify`, { addLabelIds: ids });
  }

  /** Remove from the inbox (labels stay, so it remains findable). */
  archive(messageId: string): void {
    this.call('post', `/messages/${encodeURIComponent(messageId)}/modify`, { removeLabelIds: ['INBOX'] });
  }

  /** Creates a draft (never sends). `raw` is the base64url message. */
  createDraft(raw: string, threadId?: string): DraftRef {
    const r = this.call('post', '/drafts', { message: { raw, ...(threadId ? { threadId } : {}) } })!;
    const m = (r.message as Json | undefined) ?? {};
    return { id: String(r.id ?? ''), messageId: String(m.id ?? ''), threadId: String(m.threadId ?? threadId ?? '') };
  }

  /** The user's existing drafts (id, message and thread). */
  listDrafts(max = 100): DraftRef[] {
    const r = this.call('get', `/drafts?maxResults=${max}`)!;
    return ((r.drafts as Json[] | undefined) ?? []).map((d) => ({ id: String(d.id), messageId: String(d.message?.id ?? ''), threadId: String(d.message?.threadId ?? '') }));
  }

  static draftUrl(messageId: string): string { return `https://mail.google.com/mail/u/0/#drafts?compose=${encodeURIComponent(messageId)}`; }
}
