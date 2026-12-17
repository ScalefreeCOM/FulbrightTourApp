import { describe, expect, it } from 'vitest';
import { dateClaims, factCheckQuestion, parseFactCheck } from '../src/core/letterFactCheck';
import { workDays } from '../src/core/invitationLetter';

const head = '17 December 2026\nDear Dr. Doe:\n';
const check = (t: string, visit = '') => dateClaims(head + t, '2027-04-04', '2027-04-07', visit, '2026-12-17');

describe('letter fact check', () => {
  it('checks the dates against the program', () => {
    expect(check('A time slot on 14 December 2026 would suit us.').map((c) => c.verdict)).toEqual(['wrong']);
    expect(check('on 14 December 2026')[0].note).toMatch(/Dates in the text: 17 December 2026; 14 December 2026\.$/);
    for (const ok of ['between April 5 and April 7, 2027', 'from 5–7 April 2027', 'April 5-7, 2027', 'vom 5. bis 7. April 2027', 'on 5 April 2027']) {
      expect(check(`${ok}. The strategy dates from 3 March 2025.`), ok).toEqual([]);
    }
    for (const sunday of ['between April 4 and April 7, 2027', 'from 4–7 April 2027', 'April 4 to 7, 2027', 'vom 4. bis 7. April 2027', '4 April – 7 April 2027', 'on 4 April 2027']) {
      expect(check(`${sunday}.`).map((c) => c.note), sunday).toEqual(['4 April 2027 is a Sunday. Visits are only possible on working days (5–7 April 2027).']);
    }
    expect(check('on 4 April 2027', '2027-04-04')).toEqual([]);
    expect(check('We visit from 5–7 April 2027; a slot on 12. März 2028 is fine.').map((c) => c.text)).toEqual(['12. März 2028']);
    expect(check('on 5 April 2027', '2027-04-06').map((c) => c.verdict)).toEqual(['unclear']);
    expect(check('on 6 April 2027', '2027-04-06')).toEqual([]);
  });

  it('names only working days in the letter', () => {
    expect(workDays('2027-04-04', '2027-04-07')).toBe('5–7 April 2027');
    expect(workDays('2027-04-08', '2027-04-13')).toBe('8–9 April 2027 and 12–13 April 2027');
    expect(workDays('2027-04-04', '2027-04-05')).toBe('5 April 2027');
    expect(workDays('2027-04-03', '2027-04-04')).toBe('3–4 April 2027');
  });

  it('confirms only with a web page', () => {
    const letter = 'The Example Ministry was founded in 1990. It visits Luxembourg and Brussels. It runs a digital program.';
    const url = 'https://example.com/a', sources = [{ title: 'a', url }];
    const answer = JSON.stringify({ claims: [
      { text: 'founded in 1990', verdict: 'confirmed', basis: 'web', note: 'Yes.', url },
      { text: 'runs a digital program', verdict: 'confirmed', basis: 'web', note: '', url: '' },
      { text: 'Example Ministry', verdict: 'confirmed', basis: 'data', note: '' },
      { text: 'never in the letter', verdict: 'confirmed', basis: 'web', url },
      { text: 'Luxembourg and Brussels', verdict: 'wrong', basis: 'data', note: 'Only Luxembourg.', url: 'http://localhost/x' },
    ] });
    const c = parseFactCheck({ answer, sources }, letter)!;
    expect(c.claims.map((x) => x.verdict)).toEqual(['wrong', 'unclear', 'confirmed']);
    expect(c.claims[0].url).toBe('');
    expect(c.summary).toBe('1 wrong, 1 to check, 1 confirmed');
    expect(parseFactCheck({ answer, sources: [] }, letter)!.claims.some((x) => x.verdict === 'confirmed')).toBe(false);
    expect(parseFactCheck({ answer: 'no idea', sources }, letter)).toBeNull();
    expect(factCheckQuestion(letter, { city: 'Luxembourg' })).toContain('the only one): Luxembourg');
  });
});
