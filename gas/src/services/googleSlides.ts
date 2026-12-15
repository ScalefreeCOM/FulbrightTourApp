import { AppError, HttpError, readableError } from '../platform';
import type { Platform } from '../platform';

/** Google Slides v1 (REST) with the signed-in user's token (scope `drive`). */
type Json = Record<string, any>;

const API = 'https://slides.googleapis.com/v1/presentations';

export class GoogleSlides {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post', url: string, body?: unknown): Json {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status === 403 && (r.body.includes('SERVICE_DISABLED') || r.body.includes('has not been used'))) {
      throw new AppError('The Google Slides API is not enabled in the Google Cloud project: enable it under APIs & Services → Library.');
    }
    if (r.status >= 400) throw new HttpError('Google Slides', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : {};
  }

  /** The presentation's structure and text. */
  get(id: string): Json { return this.call('get', `${API}/${encodeURIComponent(id)}`); }

  batchUpdate(id: string, requests: Json[]): void {
    if (requests.length === 0) return;
    this.call('post', `${API}/${encodeURIComponent(id)}:batchUpdate`, { requests });
  }
}
