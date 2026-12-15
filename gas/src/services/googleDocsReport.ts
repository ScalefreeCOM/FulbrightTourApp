import { AppError, HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { MIME } from './drive';
import type { DriveFile } from './drive';

/** Google Docs v1 (REST, scope `documents`) for the reports, and the HTML-upload fallback through Drive. */
type Json = Record<string, any>;

const API = 'https://docs.googleapis.com/v1/documents';

export class GoogleDocs {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post', url: string, body?: unknown): Json {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status === 403 && (r.body.includes('SERVICE_DISABLED') || r.body.includes('has not been used'))) {
      throw new AppError('The Google Docs API is not enabled in the Google Cloud project: enable it under APIs & Services → Library.');
    }
    if (r.status >= 400) throw new HttpError('Google Docs', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : {};
  }

  /** The document's structure (body with indexes). */
  get(id: string): Json { return this.call('get', `${API}/${encodeURIComponent(id)}`); }

  batchUpdate(id: string, requests: Json[]): void {
    if (requests.length === 0) return;
    this.call('post', `${API}/${encodeURIComponent(id)}:batchUpdate`, { requests });
  }

  /** Creates a Google Doc from HTML in `parentId` (Drive converts it). */
  createFromHtml(name: string, html: string, parentId: string): DriveFile {
    const boundary = `b${this.p.uuid().replace(/[^A-Za-z0-9]/g, '')}`;
    const meta = JSON.stringify({ name, mimeType: MIME.doc, parents: [parentId] });
    const body = `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${meta}\r\n` +
      `--${boundary}\r\nContent-Type: text/html; charset=UTF-8\r\n\r\n${html}\r\n--${boundary}--`;
    const r = this.p.http({
      url: 'https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&supportsAllDrives=true&fields=id,name,mimeType,webViewLink',
      method: 'post', headers: { Authorization: `Bearer ${this.p.googleToken()}` }, contentType: `multipart/related; boundary=${boundary}`, body,
    });
    if (r.status >= 400) throw new HttpError('Google Drive', r.status, readableError(r.body));
    return JSON.parse(r.body) as DriveFile;
  }
}
