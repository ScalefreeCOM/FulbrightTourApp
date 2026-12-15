import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG, PROP, configProblems, googleId, loadConfig, saveConfig, saveLetterSampleText } from '../src/core/config';
import { fakePlatform } from './helpers/fakePlatform';

describe('config', () => {
  it('falls back to the defaults', () => {
    expect(loadConfig(fakePlatform())).toEqual(DEFAULT_CONFIG);
  });

  it('user override beats script property beats defaults', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.config, JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', defaultCountryCallingCode: '+32' }));
    p.userProps.set(PROP.userConfig, JSON.stringify({ defaultCountryCallingCode: '+43' }));
    const c = loadConfig(p);
    expect(c.salesforceURL).toBe('https://org.example.my.salesforce.com');
    expect(c.defaultCountryCallingCode).toBe('+43');
    expect(c.apiVersion).toBe('v62.0');
  });

  it('drops unknown keys and wrong types', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.config, JSON.stringify({ evil: 'x', salesforceConsumerKey: 5, aiProvider: 'other', calendarGuests: ['a@example.com', 3] }));
    const c = loadConfig(p);
    expect(c.salesforceConsumerKey).toBe('');
    expect(c.aiProvider).toBe('gemini');
    expect(c.calendarGuests).toEqual([]);
    expect((c as unknown as Record<string, unknown>).evil).toBeUndefined();
  });

  it('survives broken JSON', () => {
    const p = fakePlatform();
    p.scriptProps.set(PROP.config, '{nope');
    expect(loadConfig(p)).toEqual(DEFAULT_CONFIG);
  });

  it('reports what is missing', () => {
    expect(configProblems(DEFAULT_CONFIG).length).toBeGreaterThan(3);
    const ok = { ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY', driveParentFolderId: 'F', agendaTemplateId: 'T' };
    expect(configProblems(ok)).toEqual([]);
    expect(configProblems({ ...ok, salesforceURL: 'http://org.example.com' })).toHaveLength(1);
  });

  it('saveConfig validates and stores', () => {
    const p = fakePlatform();
    const r = saveConfig(p, { salesforceURL: ' https://org.example.my.salesforce.com ', junk: 1 });
    expect(r.saved.salesforceURL).toBe('https://org.example.my.salesforce.com');
    expect(r.problems.length).toBeGreaterThan(0);
    expect(p.scriptProps.get(PROP.config)).not.toContain('junk');
  });

  it('refuses a sample text that does not fit a property', () => {
    expect(() => saveLetterSampleText(fakePlatform(), 'x'.repeat(9000))).toThrow(/too long/);
  });

  it('extracts Google ids from URLs', () => {
    expect(googleId('https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQ/edit')).toBe('1AbCdEfGhIjKlMnOpQ');
    expect(googleId('https://drive.google.com/drive/folders/1AbCdEfGhIjKlMnOpQ?usp=sharing')).toBe('1AbCdEfGhIjKlMnOpQ');
    expect(googleId('1AbCdEfGhIjKlMnOpQ')).toBe('1AbCdEfGhIjKlMnOpQ');
  });
});
