import { AppError, HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { Drive } from './drive';
import { fillRequests, hideTagRequests, latestApproval, plainText, reviewRole, unfilledPlaceholders } from '../core/invitationLetter';
import type { Approval, DocsRequest } from '../core/invitationLetter';

/**
 * Google Docs / Drive calls of the invitation-letter workflow, through REST with the signed-in user's token
 * (scopes `documents` and `drive`): no DocumentApp, so it runs under test with the fake platform.
 * Port of Services/GoogleClient+Letters.swift (as committed).
 */

type Json = Record<string, any>;

const DOCS = 'https://docs.googleapis.com/v1/documents';
const DRIVE_FILES = 'https://www.googleapis.com/drive/v3/files';

function call(p: Platform, method: 'get' | 'post', url: string, body?: unknown): Json {
  const r = p.http({
    url, method, headers: { Authorization: `Bearer ${p.googleToken()}` },
    ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
  });
  if (r.status >= 400) {
    const detail = readableError(r.body);
    if (r.status === 404 || r.status === 403) throw new AppError(`Google Docs or Drive refused the request (${r.status}): ${detail}. Check that you can open the template and the tour folder.`);
    throw new HttpError('Google Docs', r.status, detail);
  }
  return r.body ? (JSON.parse(r.body) as Json) : {};
}

/** A Google Doc's structure (the body of the first tab is in `body`). */
export function getDocument(p: Platform, id: string): Json {
  return call(p, 'get', `${DOCS}/${encodeURIComponent(id)}`);
}

/** Applies Docs API requests (replaceAllText, insertText, updateTextStyle ...) in one batch. Returns the replies. */
export function updateDocument(p: Platform, id: string, requests: DocsRequest[]): Json[] {
  if (requests.length === 0) return [];
  const r = call(p, 'post', `${DOCS}/${encodeURIComponent(id)}:batchUpdate`, { requests });
  return (r.replies as Json[] | undefined) ?? [];
}

/** Plain text of a Google Doc. */
export function documentText(p: Platform, id: string): string {
  return plainText(getDocument(p, id));
}

/** The sub-folder with this name in `parent` (created if missing). */
export function letterFolder(p: Platform, parentFolderId: string, name: string): string {
  return new Drive(p).ensureFolder(parentFolderId, name).id;
}

/** Open (unresolved) comments on a file: review remarks that are not dealt with yet. */
export function openComments(p: Platform, id: string): string[] {
  const url = `${DRIVE_FILES}/${encodeURIComponent(id)}/comments?fields=${encodeURIComponent('comments(content,resolved,deleted,author(displayName))')}&pageSize=100`;
  const r = call(p, 'get', url);
  return ((r.comments as Json[] | undefined) ?? [])
    .filter((c) => c.resolved !== true && c.deleted !== true)
    .map((c) => {
      const who = typeof c.author?.displayName === 'string' ? c.author.displayName : '';
      return (who === '' ? '' : `${who}: `) + (typeof c.content === 'string' ? c.content : '');
    });
}

/**
 * Shares the Doc with one person through Google Drive; Google emails them the link with the message.
 * Returns false if they own the Doc (nothing to share, no email).
 */
export function shareForReview(p: Platform, id: string, email: string, message: string): boolean {
  const base = `${DRIVE_FILES}/${encodeURIComponent(id)}/permissions?supportsAllDrives=true`;
  let existing: { email: string; role: string }[] = [];
  try {
    const r = call(p, 'get', `${base}&pageSize=100&fields=${encodeURIComponent('permissions(emailAddress,role)')}`);
    existing = ((r.permissions as Json[] | undefined) ?? []).map((x) => ({ email: String(x.emailAddress ?? ''), role: String(x.role ?? '') }));
  } catch { /* not readable for everyone (shared drives): then commenter, which never lowers inherited access there */ }
  const role = reviewRole(existing, email);
  if (!role) return false;
  call(p, 'post', `${base}&sendNotificationEmail=true&emailMessage=${encodeURIComponent(message)}`, { type: 'user', role, emailAddress: email });
  return true;
}

/** Google allows an approval on this file (depends on the Workspace edition, the admin's settings and the owner's domain). */
export function canRequestApproval(p: Platform, id: string): boolean {
  const r = call(p, 'get', `${DRIVE_FILES}/${encodeURIComponent(id)}?supportsAllDrives=true&fields=${encodeURIComponent('capabilities(canStartApproval)')}`);
  return r.capabilities?.canStartApproval === true;
}

/** The running approval of the file, else the latest one; null = none was requested. */
export function approval(p: Platform, id: string): Approval | null {
  const fields = 'items(approvalId,status,createTime,reviewerResponses(reviewer(displayName,emailAddress),response))';
  return latestApproval(call(p, 'get', `${DRIVE_FILES}/${encodeURIComponent(id)}/approvals?pageSize=100&fields=${encodeURIComponent(fields)}`));
}

/** Cancels the running approval, if any. */
export function cancelApproval(p: Platform, id: string): void {
  const a = approval(p, id);
  if (a?.running) call(p, 'post', `${DRIVE_FILES}/${encodeURIComponent(id)}/approvals/${encodeURIComponent(a.id)}:cancel?fields=approvalId`, {});
}

/**
 * Asks the people to approve the file; Google notifies them. An approval resets when the text changes, and the file is
 * locked once all approved. A request still running is replaced.
 */
export function requestApproval(p: Platform, id: string, emails: string[], message: string): void {
  cancelApproval(p, id);
  call(p, 'post', `${DRIVE_FILES}/${encodeURIComponent(id)}/approvals:start?fields=approvalId`, { reviewerEmails: emails, message, fileContentChangeBehavior: 'RESET_APPROVAL' });
}

/** Adds a comment to the file as a whole. */
export function addComment(p: Platform, id: string, content: string): void {
  call(p, 'post', `${DRIVE_FILES}/${encodeURIComponent(id)}/comments?fields=id`, { content });
}

export interface CreatedLetter { id: string; url: string; folderId: string; unfilled: string[] }

/**
 * Copies the template into the letters folder and fills the placeholders: the signature block is added when the
 * template has none, {{body}} is replaced first (it may contain placeholders itself), the PandaDoc signature tags are
 * made white (invisible, but still read when the desktop app sends the letter for signature).
 */
export function createLetterDocument(p: Platform, o: {
  templateId: string; templateText: string; tourFolderId: string; folderName: string; name: string; values: Record<string, string>;
}): CreatedLetter {
  const folderId = letterFolder(p, o.tourFolderId, o.folderName);
  const doc = new Drive(p).copy(o.templateId, o.name, folderId);
  updateDocument(p, doc.id, fillRequests(o.values, o.templateText));
  const filled = getDocument(p, doc.id);
  updateDocument(p, doc.id, hideTagRequests(filled));
  return { id: doc.id, url: Drive.docUrl(doc.id), folderId, unfilled: unfilledPlaceholders(plainText(filled)) };
}
