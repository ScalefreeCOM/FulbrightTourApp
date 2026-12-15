import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { createCtx } from '../src/server/registry';
import { coreApi } from '../src/server/coreApi';
import { fakePlatform } from './helpers/fakePlatform';

function ctxFor(email: string, admins = 'admin@example.com') {
  const p = fakePlatform({ email });
  p.scriptProps.set('admins', admins);
  return { p, ctx: createCtx(p) };
}

describe('coreApi', () => {
  it('getState reports the user, admin flag and missing configuration, and only whether the person has their own keys', () => {
    const { p, ctx } = ctxFor('admin@example.com');
    p.userProps.set('key.gemini', 'SECRET-VALUE');
    const s = coreApi.getState(createCtx(p), {}) as any;
    expect(s.isAdmin).toBe(true);
    expect(s.configProblems.length).toBeGreaterThan(0);
    expect(s.secrets).toEqual({ gemini: true, claude: false, stripe: false, pandadoc: false });
    expect(JSON.stringify(s)).not.toContain('SECRET-VALUE');
    expect(ctx.isAdmin).toBe(true);
  });

  it('only administrators change the organisation settings', () => {
    const { ctx } = ctxFor('member@example.com');
    expect(ctx.isAdmin).toBe(false);
    expect(() => coreApi.saveSettings(ctx, { config: {} })).toThrow(/administrators/);
    expect(() => coreApi.getSettings(ctx, {})).toThrow(/administrators/);
  });

  it('admin saves settings and a letter text', () => {
    const { p, ctx } = ctxFor('Admin@Example.com');
    const r = coreApi.saveSettings(ctx, { config: { salesforceURL: 'https://org.example.my.salesforce.com' }, letterSampleText: 'Dear …' }) as any;
    expect(r.config.salesforceURL).toBe('https://org.example.my.salesforce.com');
    expect(p.scriptProps.get(PROP.letterSampleText)).toBe('Dear …');
  });

  it('every person keeps their own keys in their own User Properties, and Script Properties are never used for keys', () => {
    const { p, ctx } = ctxFor('member@example.com');
    expect(coreApi.saveMyKey(ctx, { name: 'claude', value: ' KEY ' })).toEqual({ name: 'claude', set: true });
    expect(p.userProps.get('key.claude')).toBe('KEY');
    expect(createCtx(p).platform.scriptProps.get(PROP.claudeKey)).toBe('KEY');
    expect(p.scriptProps.get(PROP.claudeKey)).toBeNull();
    // a key left in the shared Script Properties is ignored
    p.scriptProps.set(PROP.geminiKey, 'SHARED');
    expect(createCtx(p).platform.scriptProps.get(PROP.geminiKey)).toBeNull();
    expect(() => coreApi.saveMyKey(ctx, { name: 'unknown', value: 'x' })).toThrow(/Unknown key/);
    expect(() => coreApi.saveMyKey(ctx, { name: 'claude', value: 'x'.repeat(501) })).toThrow(/too long/);
    coreApi.saveMyKey(ctx, { name: 'claude', value: '' });
    expect(p.userProps.get('key.claude')).toBeNull();
  });

  it("one person's key is not visible to another person's requests", () => {
    const a = ctxFor('a@example.com'); const b = ctxFor('b@example.com');
    coreApi.saveMyKey(a.ctx, { name: 'stripe', value: 'A-KEY' });
    expect(createCtx(b.p).platform.scriptProps.get(PROP.stripeKey)).toBeNull();
  });

  it('mapping override must be valid JSON and can be removed', () => {
    const { p, ctx } = ctxFor('admin@example.com');
    expect(() => coreApi.saveMappingOverride(ctx, { text: '{nope' })).toThrow(/not valid JSON/);
    coreApi.saveMappingOverride(ctx, { text: '{"member":{"birthDate":"DOB__c"}}' });
    expect(createCtx(p).mapping.get('member.birthDate')).toBe('DOB__c');
    coreApi.saveMappingOverride(ctx, { text: '' });
    expect(createCtx(p).mapping.get('member.birthDate')).toBe('Birth_Date__c');
  });

  it('connect url comes from the Salesforce client', () => {
    const { p, ctx } = ctxFor('admin@example.com');
    p.scriptProps.set(PROP.config, JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' }));
    const url = (coreApi.salesforceConnectUrl(createCtx(p), {}) as any).url as string;
    expect(url).toContain('/services/oauth2/authorize?');
    void ctx;
  });
});
