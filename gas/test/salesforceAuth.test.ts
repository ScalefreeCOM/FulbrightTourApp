import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG } from '../src/core/config';
import { Mapping } from '../src/core/mapping';
import { SF_PROP, SalesforceClient } from '../src/services/salesforce';
import { fakePlatform, json } from './helpers/fakePlatform';

const config = { ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' };

function setup() {
  const p = fakePlatform();
  return { p, sf: new SalesforceClient(p, config, new Mapping()) };
}

describe('Salesforce sign-in', () => {
  it('builds the authorize URL with PKCE and the web app as callback', () => {
    const { p, sf } = setup();
    const url = new URL(sf.authorizeUrl());
    expect(url.origin + url.pathname).toBe('https://org.example.my.salesforce.com/services/oauth2/authorize');
    expect(url.searchParams.get('client_id')).toBe('KEY');
    expect(url.searchParams.get('redirect_uri')).toBe(p.webAppUrl());
    expect(url.searchParams.get('code_challenge_method')).toBe('S256');
    expect(url.searchParams.get('code_challenge')).toBe(`sha(${'r'.repeat(64)})`);
    expect(p.userProps.keys().some((k) => k.startsWith(SF_PROP.pkcePrefix))).toBe(true);
  });

  it('exchanges the code once and stores the tokens per user', () => {
    const { p, sf } = setup();
    sf.authorizeUrl();
    p.respond((r) => (r.url.endsWith('/services/oauth2/token') ? json({ access_token: 'A1', refresh_token: 'R1', instance_url: 'https://inst.example.my.salesforce.com' }) : undefined));
    const state = 'r'.repeat(24);
    sf.completeAuth('CODE', state);
    expect(p.userProps.get(SF_PROP.refresh)).toBe('R1');
    expect(p.userProps.get(SF_PROP.access)).toBe('A1');
    expect(sf.isConnected).toBe(true);
    const body = p.requests.at(-1)!.body!;
    expect(body).toContain('grant_type=authorization_code');
    expect(body).toContain('code_verifier=' + 'r'.repeat(64));
    expect(() => sf.completeAuth('CODE', state)).toThrow(/unknown or was already used/);
  });

  it('rejects an unknown state', () => {
    expect(() => setup().sf.completeAuth('CODE', 'nope')).toThrow(/unknown/);
  });

  it('rejects a sign-in that took too long', () => {
    const { p, sf } = setup();
    sf.authorizeUrl();
    p.clock.value = new Date(p.clock.value.getTime() + 20 * 60 * 1000);
    expect(() => sf.completeAuth('CODE', 'r'.repeat(24))).toThrow(/too long/);
  });

  it('refreshes on 401 and retries once', () => {
    const { p, sf } = setup();
    p.userProps.set(SF_PROP.refresh, 'R1'); p.userProps.set(SF_PROP.access, 'OLD'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
    p.respond((r) => (r.url.endsWith('/services/oauth2/token') ? json({ access_token: 'NEW' }) : undefined));
    p.respond((r) => (r.headers?.Authorization === 'Bearer OLD' ? { status: 401, body: '[{"message":"expired","errorCode":"INVALID_SESSION_ID"}]' } : undefined));
    p.respond((r) => (r.headers?.Authorization === 'Bearer NEW' ? json({ totalSize: 3, records: [] }) : undefined));
    expect(sf.count('SELECT COUNT() FROM Lead')).toBe(3);
  });

  it('signs out cleanly when the refresh token was revoked', () => {
    const { p, sf } = setup();
    p.userProps.set(SF_PROP.refresh, 'R1'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
    p.respond((r) => (r.url.endsWith('/services/oauth2/token') ? { status: 400, body: '{"error":"invalid_grant"}' } : undefined));
    expect(() => sf.call('GET', '/limits')).toThrow(/expired/);
    expect(sf.isConnected).toBe(false);
  });

  it('pages through query results', () => {
    const { p, sf } = setup();
    p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
    p.respond((r) => (r.url.includes('/query?q=') ? json({ records: [{ Id: '1' }], nextRecordsUrl: '/services/data/v62.0/query/01gNEXT' }) : undefined));
    p.respond((r) => (r.url.endsWith('/query/01gNEXT') ? json({ records: [{ Id: '2' }] }) : undefined));
    expect(sf.query('SELECT Id FROM Lead').map((x) => x.Id)).toEqual(['1', '2']);
  });

  it('escapes SOQL literals', () => {
    expect(SalesforceClient.esc("O'Brien\\")).toBe("O\\'Brien\\\\");
    expect(SalesforceClient.likeEsc('50%_x')).toBe('50\\%\\_x');
  });

  it('updates in chunks of 200 with per-record results', () => {
    const { p, sf } = setup();
    p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
    p.respond((r) => {
      if (!r.url.endsWith('/composite/sobjects')) return undefined;
      const recs = JSON.parse(r.body!).records as { Id: string }[];
      return json(recs.map((x) => (x.Id === 'bad' ? { success: false, errors: [{ message: 'nope' }] } : { success: true, id: x.Id })));
    });
    const input = Array.from({ length: 250 }, (_, i) => ({ id: i === 7 ? 'bad' : `id${i}`, fields: { Email: 'a@example.com' } }));
    const res = sf.updateMany('Lead', input);
    expect(p.requests.filter((r) => r.url.endsWith('/composite/sobjects'))).toHaveLength(2);
    expect(res).toHaveLength(250);
    expect(res[7]).toEqual({ id: 'bad', success: false, error: 'nope' });
    expect(res[8].success).toBe(true);
  });
});
