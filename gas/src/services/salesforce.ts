import { AppError, HttpError, formBody, readableError } from '../platform';
import type { HttpResponse, Platform } from '../platform';
import type { AppConfig } from '../core/config';
import { Mapping } from '../core/mapping';

/**
 * Salesforce REST client: sign-in (OAuth authorization code + PKCE, no client secret) and the generic calls.
 * The domain methods (programs, members, host visits, …) are plain functions in `salesforce*.ts` that take this client.
 *
 * Tokens are per Google account (User Properties). The web app's own address (`/exec`) is the OAuth callback, so
 * it must be registered as a callback URL of the Salesforce External Client App.
 */

export const SF_PROP = {
  refresh: 'sf.refresh',
  access: 'sf.access',
  instance: 'sf.instance',
  pkcePrefix: 'sf.pkce.',
} as const;

type Json = Record<string, any>;

export class SalesforceClient {
  constructor(public readonly platform: Platform, public readonly config: AppConfig, public readonly mapping: Mapping) {}

  get loginURL(): string { return this.config.salesforceURL; }
  get isConnected(): boolean { return this.platform.userProps.get(SF_PROP.refresh) !== null; }
  get instanceURL(): string { return this.platform.userProps.get(SF_PROP.instance) ?? ''; }
  private get base(): string { return `${this.instanceURL}/services/data/${this.config.apiVersion}`; }
  get redirectURI(): string { return this.platform.webAppUrl(); }

  // MARK: Auth

  /** The address to send the user to. Remembers the PKCE verifier for the return trip. */
  authorizeUrl(): string {
    if (!this.config.salesforceConsumerKey || !this.loginURL) throw new AppError('Salesforce is not configured yet (Settings → Organisation).');
    const p = this.platform;
    const verifier = p.randomString(64);
    const state = p.randomString(24);
    p.userProps.set(SF_PROP.pkcePrefix + state, JSON.stringify({ verifier, at: p.now().toISOString() }));
    return `${this.loginURL}/services/oauth2/authorize?` + formBody({
      response_type: 'code',
      client_id: this.config.salesforceConsumerKey,
      redirect_uri: this.redirectURI,
      code_challenge: p.sha256Base64Url(verifier),
      code_challenge_method: 'S256',
      scope: 'api refresh_token',
      state,
    });
  }

  /** Called when Salesforce sends the user back with `?code=…&state=…`. */
  completeAuth(code: string, state: string): void {
    const p = this.platform;
    const key = SF_PROP.pkcePrefix + state;
    const saved = p.userProps.get(key);
    if (!saved) throw new AppError('This sign-in link is unknown or was already used. Start again with "Connect Salesforce".');
    p.userProps.remove(key);
    const { verifier, at } = JSON.parse(saved) as { verifier: string; at: string };
    if (p.now().getTime() - new Date(at).getTime() > 15 * 60 * 1000) throw new AppError('This sign-in took too long. Start again with "Connect Salesforce".');
    this.requestToken({
      grant_type: 'authorization_code', code, client_id: this.config.salesforceConsumerKey,
      redirect_uri: this.redirectURI, code_verifier: verifier,
    });
    this.cleanUpOldPkce();
  }

  disconnect(): void {
    for (const k of [SF_PROP.refresh, SF_PROP.access, SF_PROP.instance]) this.platform.userProps.remove(k);
  }

  private cleanUpOldPkce(): void {
    const u = this.platform.userProps;
    for (const k of u.keys()) if (k.startsWith(SF_PROP.pkcePrefix)) u.remove(k);
  }

  /** Gets a new access token with the saved refresh token. */
  refresh(): void {
    const p = this.platform;
    const rt = p.userProps.get(SF_PROP.refresh);
    if (!rt) throw new AppError('Salesforce is not connected.');
    try {
      this.requestToken({ grant_type: 'refresh_token', refresh_token: rt, client_id: this.config.salesforceConsumerKey });
    } catch (e) {
      if (e instanceof HttpError && e.detail.includes('invalid_grant')) {
        this.disconnect();
        throw new AppError('Your Salesforce sign-in has expired. Open Settings and click "Connect Salesforce" again.');
      }
      throw e;
    }
  }

  private requestToken(params: Record<string, string>): void {
    const r = this.platform.http({ url: `${this.loginURL}/services/oauth2/token`, method: 'post', contentType: 'application/x-www-form-urlencoded', body: formBody(params) });
    if (r.status >= 400) throw new HttpError('Salesforce auth', r.status, r.body.includes('invalid_grant') ? 'invalid_grant' : readableError(r.body));
    const obj = JSON.parse(r.body) as Json;
    const u = this.platform.userProps;
    if (typeof obj.access_token === 'string') u.set(SF_PROP.access, obj.access_token);
    if (typeof obj.refresh_token === 'string') u.set(SF_PROP.refresh, obj.refresh_token);
    if (typeof obj.instance_url === 'string') u.set(SF_PROP.instance, obj.instance_url);
  }

  // MARK: Requests

  /** One REST call. `path` is relative to /services/data/vXX.X, or starts with /services. Returns parsed JSON (null for 204). */
  call(method: 'GET' | 'POST' | 'PATCH' | 'DELETE' | 'PUT', path: string, body?: unknown, retry = true): any {
    const p = this.platform;
    if (!p.userProps.get(SF_PROP.access)) this.refresh();
    const url = path.startsWith('/services') ? this.instanceURL + path : this.base + path;
    const r: HttpResponse = p.http({
      url, method: method.toLowerCase() as 'get',
      headers: { Authorization: `Bearer ${p.userProps.get(SF_PROP.access)}`, Accept: 'application/json' },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status === 401 && retry) {
      p.userProps.remove(SF_PROP.access);
      this.refresh();
      return this.call(method, path, body, false);
    }
    if (r.status >= 400) throw new HttpError('Salesforce', r.status, readableError(r.body));
    return r.body ? JSON.parse(r.body) : null;
  }

  /** SOQL with paging. */
  query(soql: string): Json[] {
    let path = `/query?q=${encodeURIComponent(soql)}`;
    const rows: Json[] = [];
    for (let guard = 0; guard < 200; guard++) {
      const obj = this.call('GET', path) as Json;
      rows.push(...((obj.records as Json[]) ?? []));
      if (typeof obj.nextRecordsUrl !== 'string') break;
      path = obj.nextRecordsUrl;
    }
    return rows;
  }

  /** `SELECT COUNT() …` → totalSize. */
  count(soql: string): number {
    const obj = this.call('GET', `/query?q=${encodeURIComponent(soql)}`) as Json;
    return typeof obj.totalSize === 'number' ? obj.totalSize : 0;
  }

  /** Tooling API query (field definitions, permission sets). */
  toolingQuery(soql: string): Json[] {
    const obj = this.call('GET', `/tooling/query?q=${encodeURIComponent(soql)}`) as Json;
    return (obj.records as Json[]) ?? [];
  }

  /** Escapes a value for use inside a SOQL string literal. */
  static esc(s: string): string { return s.replace(/\\/g, '\\\\').replace(/'/g, "\\'"); }
  esc(s: string): string { return SalesforceClient.esc(s); }

  /** Escapes a value for a SOQL LIKE pattern. */
  static likeEsc(s: string): string { return SalesforceClient.esc(s).replace(/%/g, '\\%').replace(/_/g, '\\_'); }

  recordURL(id: string): string { return `${this.instanceURL}/${id}`; }

  /** Updates many records of one object in chunks of 200 (composite sObject collections). Returns per-record results. */
  updateMany(object: string, records: { id: string; fields: Json }[]): { id: string; success: boolean; error?: string }[] {
    const out: { id: string; success: boolean; error?: string }[] = [];
    for (let i = 0; i < records.length; i += 200) {
      const chunk = records.slice(i, i + 200);
      const res = this.call('PATCH', '/composite/sobjects', {
        allOrNone: false,
        records: chunk.map((r) => ({ attributes: { type: object }, Id: r.id, ...r.fields })),
      }) as Json[];
      chunk.forEach((r, j) => {
        const x = res[j] ?? {};
        out.push({ id: r.id, success: x.success === true, error: x.success === true ? undefined : ((x.errors as Json[] | undefined)?.[0]?.message ?? 'unknown error') });
      });
    }
    return out;
  }

  /** Creates many records of one object in chunks of 200. Returns the new ids (null where it failed). */
  createMany(object: string, records: Json[]): { id: string | null; error?: string }[] {
    const out: { id: string | null; error?: string }[] = [];
    for (let i = 0; i < records.length; i += 200) {
      const chunk = records.slice(i, i + 200);
      const res = this.call('POST', '/composite/sobjects', {
        allOrNone: false, records: chunk.map((r) => ({ attributes: { type: object }, ...r })),
      }) as Json[];
      chunk.forEach((_, j) => {
        const x = res[j] ?? {};
        out.push(x.success === true ? { id: x.id as string } : { id: null, error: (x.errors as Json[] | undefined)?.[0]?.message ?? 'unknown error' });
      });
    }
    return out;
  }
}
