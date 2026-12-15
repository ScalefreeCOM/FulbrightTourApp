import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { ACCESS_PROP, checkAccess, verifySalesforceUser } from '../src/server/access';
import { coreApi } from '../src/server/coreApi';
import { createCtx } from '../src/server/registry';
import { fakePlatform, json } from './helpers/fakePlatform';

const CONFIG = JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' });

function setup(email: string, admins = 'admin@example.com') {
  const p = fakePlatform({ email });
  p.scriptProps.set('admins', admins);
  p.scriptProps.set(PROP.config, CONFIG);
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  return { p, ctx: createCtx(p) };
}

/** A Salesforce that knows one signed-in user; `rows` is what the User table query answers. */
function salesforce(p: ReturnType<typeof fakePlatform>, rows: unknown[]) {
  p.respond((r) => {
    if (r.url.endsWith('/services/oauth2/userinfo')) return json({ user_id: '005000000000001AAA', email: 'ignored@example.com' });
    if (r.url.includes('/query')) return json({ totalSize: rows.length, done: true, records: rows });
    return undefined;
  });
}

describe('access', () => {
  it('lets a Salesforce user with the same email in and remembers it', () => {
    const { p, ctx } = setup('Jane.Doe@example.com');
    salesforce(p, [{ Id: '005000000000001AAA' }]);
    verifySalesforceUser(p, ctx.sf);
    expect(p.userProps.get(ACCESS_PROP)).toBe('jane.doe@example.com');
    const soql = decodeURIComponent(p.requests.find((r) => r.url.includes('/query'))!.url);
    expect(soql).toContain("Email = 'jane.doe@example.com'");
    expect(soql).toContain('IsActive = true');
    expect(soql).toContain("Id = '005000000000001AAA'");
    expect(() => checkAccess(createCtx(p), 'listPrograms')).not.toThrow();
  });

  it('refuses a Google account that is not in the Salesforce user table and drops the connection', () => {
    const { p, ctx } = setup('someone@example.com');
    salesforce(p, []);
    expect(() => verifySalesforceUser(p, ctx.sf)).toThrow(/No active Salesforce user/);
    expect(p.userProps.get(SF_PROP.refresh)).toBeNull();
    expect(p.userProps.get(ACCESS_PROP)).toBeNull();
    expect(() => checkAccess(createCtx(p), 'listPrograms')).toThrow(/do not have access/);
  });

  it('refuses when Google gives no email address', () => {
    const { p, ctx } = setup('');
    salesforce(p, [{ Id: 'x' }]);
    expect(() => verifySalesforceUser(p, ctx.sf)).toThrow(/email address could not be read/);
    expect(() => checkAccess(ctx, 'getState')).toThrow(/email address could not be read/);
  });

  it('a verification made for another Google account does not count', () => {
    const { p } = setup('other@example.com');
    p.userProps.set(ACCESS_PROP, 'jane.doe@example.com');
    expect(() => checkAccess(createCtx(p), 'listPrograms')).toThrow(/do not have access/);
  });

  it('without a Salesforce connection nothing but sign-in works', () => {
    const { p } = setup('jane.doe@example.com');
    p.userProps.set(ACCESS_PROP, 'jane.doe@example.com');
    p.userProps.remove(SF_PROP.refresh);
    const ctx = createCtx(p);
    expect(() => checkAccess(ctx, 'listPrograms')).toThrow(/do not have access/);
    for (const open of ['getState', 'salesforceConnectUrl', 'salesforceDisconnect']) expect(() => checkAccess(ctx, open)).not.toThrow();
  });

  it('administrators may configure the app before they can sign in, but nothing else', () => {
    const { ctx } = setup('admin@example.com');
    expect(() => checkAccess(ctx, 'saveSettings')).not.toThrow();
    expect(() => checkAccess(ctx, 'saveMappingOverride')).not.toThrow();
    expect(() => checkAccess(ctx, 'loadMembers')).toThrow(/do not have access/);
  });

  it('other people cannot reach the settings handlers', () => {
    const { ctx } = setup('jane.doe@example.com');
    expect(() => checkAccess(ctx, 'saveSettings')).toThrow(/do not have access/);
  });

  it('getState tells a stranger nothing about the setup', () => {
    const { p, ctx } = setup('stranger@example.com');
    p.userProps.remove(SF_PROP.refresh); p.userProps.remove(SF_PROP.instance);
    p.userProps.set('key.gemini', 'SECRET-VALUE');
    const s = coreApi.getState(ctx, {}) as any;
    expect(s.authorized).toBe(false);
    expect(JSON.stringify(s)).not.toContain('example.my.salesforce.com');
    expect(JSON.stringify(s)).not.toContain('SECRET-VALUE');
    expect(s.secrets).toEqual({});
  });
});
