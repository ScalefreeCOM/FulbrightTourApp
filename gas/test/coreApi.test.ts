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
  it('getState reports the user, admin flag and missing configuration, without secret values', () => {
    const { p, ctx } = ctxFor('admin@example.com');
    p.scriptProps.set(PROP.geminiKey, 'SECRET-VALUE');
    const s = coreApi.getState(ctx, {}) as any;
    expect(s.isAdmin).toBe(true);
    expect(s.configProblems.length).toBeGreaterThan(0);
    expect(s.secrets.gemini).toBe(true);
    expect(s.secrets.claude).toBe(false);
    expect(JSON.stringify(s)).not.toContain('SECRET-VALUE');
  });

  it('only administrators change settings and secrets', () => {
    const { ctx } = ctxFor('member@example.com');
    expect(ctx.isAdmin).toBe(false);
    expect(() => coreApi.saveSettings(ctx, { config: {} })).toThrow(/administrators/);
    expect(() => coreApi.saveSecret(ctx, { name: 'gemini', value: 'x' })).toThrow(/administrators/);
    expect(() => coreApi.getSettings(ctx, {})).toThrow(/administrators/);
  });

  it('admin saves settings, a letter text and a secret; the secret is never returned', () => {
    const { p, ctx } = ctxFor('Admin@Example.com');
    const r = coreApi.saveSettings(ctx, { config: { salesforceURL: 'https://org.example.my.salesforce.com' }, letterSampleText: 'Dear …' }) as any;
    expect(r.config.salesforceURL).toBe('https://org.example.my.salesforce.com');
    expect(p.scriptProps.get(PROP.letterSampleText)).toBe('Dear …');
    const out = coreApi.saveSecret(ctx, { name: 'claude', value: ' KEY ' }) as any;
    expect(out).toEqual({ name: 'claude', set: true });
    expect(p.scriptProps.get(PROP.claudeKey)).toBe('KEY');
    expect(() => coreApi.saveSecret(ctx, { name: 'unknown', value: 'x' })).toThrow(/Unknown secret/);
    coreApi.saveSecret(ctx, { name: 'claude', value: '' });
    expect(p.scriptProps.get(PROP.claudeKey)).toBeNull();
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
