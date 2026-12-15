import { HttpError, readableError } from '../platform';
import type { Platform } from '../platform';

/**
 * Google Drive REST v3 with the signed-in user's token (scope `drive`). Shared by every module that touches Drive.
 * `supportsAllDrives` is always on: the tour folders live in a shared drive.
 */

type Json = Record<string, any>;

export interface DriveFile { id: string; name: string; mimeType: string; modifiedTime?: string; parents?: string[]; webViewLink?: string; description?: string }

export const MIME = {
  folder: 'application/vnd.google-apps.folder',
  doc: 'application/vnd.google-apps.document',
  slides: 'application/vnd.google-apps.presentation',
  form: 'application/vnd.google-apps.form',
  sheet: 'application/vnd.google-apps.spreadsheet',
} as const;

const FILES = 'https://www.googleapis.com/drive/v3/files';
const FIELDS = 'id,name,mimeType,modifiedTime,parents,webViewLink,description';

export class Drive {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post' | 'patch' | 'delete', url: string, body?: unknown): Json | null {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status >= 400) throw new HttpError('Google Drive', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : null;
  }

  /** Drive query strings quote with single quotes. */
  static q(s: string): string { return s.replace(/\\/g, '\\\\').replace(/'/g, "\\'"); }

  list(query: string, pageSize = 100): DriveFile[] {
    const out: DriveFile[] = [];
    let token = '';
    for (let guard = 0; guard < 50; guard++) {
      const url = `${FILES}?q=${encodeURIComponent(query)}&fields=${encodeURIComponent(`nextPageToken,files(${FIELDS})`)}&pageSize=${pageSize}&supportsAllDrives=true&includeItemsFromAllDrives=true&orderBy=name${token ? `&pageToken=${encodeURIComponent(token)}` : ''}`;
      const obj = this.call('get', url)!;
      out.push(...((obj.files as DriveFile[]) ?? []));
      token = (obj.nextPageToken as string) ?? '';
      if (!token) break;
    }
    return out;
  }

  get(id: string): DriveFile {
    return this.call('get', `${FILES}/${encodeURIComponent(id)}?fields=${encodeURIComponent(FIELDS)}&supportsAllDrives=true`) as unknown as DriveFile;
  }

  /** Children of a folder (not trashed). */
  children(folderId: string, extra = ''): DriveFile[] {
    return this.list(`'${Drive.q(folderId)}' in parents and trashed = false${extra ? ' and ' + extra : ''}`);
  }

  findChild(folderId: string, name: string, mimeType?: string): DriveFile | undefined {
    return this.children(folderId, `name = '${Drive.q(name)}'${mimeType ? ` and mimeType = '${mimeType}'` : ''}`)[0];
  }

  createFolder(parentId: string, name: string): DriveFile {
    return this.call('post', `${FILES}?fields=${encodeURIComponent(FIELDS)}&supportsAllDrives=true`, { name, mimeType: MIME.folder, parents: [parentId] }) as unknown as DriveFile;
  }

  /** The child folder with this name; created when missing. */
  ensureFolder(parentId: string, name: string): DriveFile {
    return this.findChild(parentId, name, MIME.folder) ?? this.createFolder(parentId, name);
  }

  copy(fileId: string, name: string, parentId: string): DriveFile {
    return this.call('post', `${FILES}/${encodeURIComponent(fileId)}/copy?fields=${encodeURIComponent(FIELDS)}&supportsAllDrives=true`, { name, parents: [parentId] }) as unknown as DriveFile;
  }

  rename(fileId: string, name: string): DriveFile {
    return this.call('patch', `${FILES}/${encodeURIComponent(fileId)}?fields=${encodeURIComponent(FIELDS)}&supportsAllDrives=true`, { name }) as unknown as DriveFile;
  }

  /** Raw bytes of a file, base64-encoded (photos). */
  downloadBase64(fileId: string): string {
    const r = this.p.httpBase64({ url: `${FILES}/${encodeURIComponent(fileId)}?alt=media&supportsAllDrives=true`, headers: { Authorization: `Bearer ${this.p.googleToken()}` } });
    if (r.status >= 400) throw new HttpError('Google Drive', r.status, `download failed (${r.status})`);
    return r.base64;
  }

  static docUrl(id: string): string { return `https://docs.google.com/document/d/${id}/edit`; }
  static slidesUrl(id: string): string { return `https://docs.google.com/presentation/d/${id}/edit`; }
  static folderUrl(id: string): string { return `https://drive.google.com/drive/folders/${id}`; }
}
