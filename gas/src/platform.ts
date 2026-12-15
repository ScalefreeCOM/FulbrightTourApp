/**
 * Everything the code needs from Google Apps Script, behind one interface, so the logic runs in unit tests
 * (Vitest) with a fake and in Apps Script with `gasPlatform`. Apps Script is synchronous: no promises anywhere.
 */

export interface HttpRequest {
  url: string;
  method?: 'get' | 'post' | 'put' | 'patch' | 'delete';
  headers?: Record<string, string>;
  /** Text body. Form bodies are built with `formBody`. */
  body?: string;
  contentType?: string;
}

export interface HttpResponse {
  status: number;
  body: string;
  headers: Record<string, string>;
}

export interface KeyValueStore {
  get(key: string): string | null;
  set(key: string, value: string): void;
  remove(key: string): void;
  keys(): string[];
}

export interface Platform {
  /** One HTTP call; never throws for HTTP error statuses (the caller decides). */
  http(req: HttpRequest): HttpResponse;
  /** Like `http`, for binary answers (photos): the body comes back base64-encoded. */
  httpBase64(req: HttpRequest): { status: number; base64: string; headers: Record<string, string> };
  /** Per Google account (Salesforce tokens, personal choices). Never holds member data. */
  userProps: KeyValueStore;
  /** Shared by the team (organisation config such as the Salesforce consumer key). Readable by script editors only. API keys are NOT kept here: they are personal (core/keys.ts). */
  scriptProps: KeyValueStore;
  /** OAuth token of the signed-in Google user for the scopes in appsscript.json (Drive/Gmail/Chat REST). */
  googleToken(): string;
  /** URL of the deployed web app ("/exec"); also the Salesforce OAuth callback. */
  webAppUrl(): string;
  /** Email of the signed-in Google user. */
  userEmail(): string;
  sha256Base64Url(text: string): string;
  randomString(length: number): string;
  uuid(): string;
  now(): Date;
  sleep(ms: number): void;
  /** Operational messages only. Never member data, file names or message texts. */
  log(message: string): void;
}

export class HttpError extends Error {
  constructor(public service: string, public status: number, public detail: string) {
    super(`${service} error ${status}: ${detail}`);
    this.name = 'HttpError';
  }
}

/** Plain user-facing problem (shown in the web app as is). */
export class AppError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'AppError';
  }
}

export function formBody(params: Record<string, string>): string {
  return Object.entries(params).map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
}

/** `{"error": {"message": …}}` (Google), `[{"message": …}]` (Salesforce), `{"error_description": …}` (OAuth) → text. */
export function readableError(body: string): string {
  try {
    const obj = JSON.parse(body);
    const first = Array.isArray(obj) ? obj[0] : obj;
    const g = first?.error;
    if (g && typeof g === 'object' && typeof g.message === 'string') return g.message;
    if (typeof first?.error_description === 'string') return first.error_description;
    if (typeof first?.message === 'string') return first.message;
    if (typeof g === 'string') return g;
  } catch { /* not JSON */ }
  return body.slice(0, 400);
}
