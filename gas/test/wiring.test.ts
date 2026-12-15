import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { handlers } from '../src/server/handlers';

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    return statSync(p).isDirectory() ? files(p) : p.endsWith('.ts') ? [p] : [];
  });
}

describe('wiring', () => {
  it('registers many handlers (duplicate names would throw on import)', () => {
    expect(Object.keys(handlers).length).toBeGreaterThan(60);
  });

  it('every api("name") call in the UI is a registered handler', () => {
    const missing: string[] = [];
    for (const f of files('src/ui')) {
      const text = readFileSync(f, 'utf8');
      for (const m of text.matchAll(/\bapi(?:<[^>]*>)?\(\s*['"]([A-Za-z0-9_]+)['"]/g)) {
        if (!Object.prototype.hasOwnProperty.call(handlers, m[1])) missing.push(`${f}: ${m[1]}`);
      }
    }
    expect(missing).toEqual([]);
  });

  it('all views exist', () => {
    const ids = files('src/ui/views').flatMap((f) => [...readFileSync(f, 'utf8').matchAll(/registerView\(\{\s*id:\s*'([a-z0-9]+)'/g)].map((m) => m[1]));
    for (const id of ['settings', 'overview', 'phase0', 'phase1', 'phase2', 'phase3', 'phase4', 'phase5', 'phase6', 'agenda', 'inbox', 'bill']) expect(ids).toContain(id);
  });

  it('uses no BigInt literals (the Apps Script parser rejects them)', () => {
    const bad = files('src').filter((f) => /\b\d+n\b/.test(readFileSync(f, 'utf8').replace(/'[^'\n]*'|"[^"\n]*"|`[^`]*`/g, '')));
    expect(bad).toEqual([]);
  });
});

describe.runIf(existsSync('dist/Code.js'))('built bundle', () => {
  it('declares the Apps Script entry points as top-level functions', () => {
    const code = readFileSync('dist/Code.js', 'utf8');
    for (const fn of ['doGet', 'callApi', 'installFirstAdmin', 'scanInboxTrigger', 'installInboxTrigger', 'removeInboxTrigger']) {
      expect(code).toMatch(new RegExp(`^function ${fn}\\(`, 'm'));
    }
  });
});
