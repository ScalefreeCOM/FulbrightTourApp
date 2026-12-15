import { describe, expect, it } from 'vitest';
import fixture from '../../test-fixtures/cleansing.json';
import { Cleanser, DEFAULT_REQUIRED_FIELDS, memberName } from '../src/core/cleansing';
import type { PassportProblem } from '../src/core/cleansing';
import { countryCode, normalizeCountry } from '../src/core/countries';
import { displayDate, isoDate, parseDate, iso, addDays } from '../src/core/dates';
import { addressFrom, addressesFrom, displayNameFrom, isValidEmail } from '../src/core/email';
import { normalizeName } from '../src/core/names';
import { ORG_COUNTRIES } from '../src/core/orgPicklists';
import { isPlausiblePassport, normalizePassport } from '../src/core/passport';
import { normalizePhone } from '../src/core/phone';
import { clean, fold } from '../src/core/text';
import type { Participant, ParticipantField } from '../src/core/types';

/**
 * The shared fixture (repo root: test-fixtures/cleansing.json) is also run by the Swift tests
 * (CleansingFixtureTests.swift). Its expected values come from the Swift code; this file must match them.
 */

const nul = <T>(v: T | null | undefined): T | null => (v === undefined ? null : v);

describe('shared fixture: helpers', () => {
  it.each(fixture.text)('text $in', (c: any) => {
    expect(clean(c.in)).toBe(c.clean);
    expect(fold(c.in)).toBe(c.fold);
  });
  it.each(fixture.names)('name $in', (c: any) => expect(normalizeName(c.in)).toBe(c.out));
  it.each(fixture.phones)('phone $in ($defaultCode)', (c: any) => expect(normalizePhone(c.in, c.defaultCode)).toBe(nul(c.out)));
  it.each(fixture.dates)('date $in', (c: any) => {
    expect(nul(isoDate(c.in))).toBe(nul(c.iso));
    expect(displayDate(c.in)).toBe(c.display);
  });
  it.each(fixture.countries)('country $in', (c: any) => {
    expect(nul(countryCode(c.in))).toBe(nul(c.code));
    expect(nul(normalizeCountry(c.in))).toBe(nul(c.normalized));
  });
  it.each(fixture.emails)('email $in', (c: any) => expect(isValidEmail(c.in)).toBe(c.valid));
  it.each(fixture.emailHeaders)('mail header $in', (c: any) => {
    expect(addressFrom(c.in)).toBe(c.address);
    expect(addressesFrom(c.in)).toEqual(c.addresses);
    expect(displayNameFrom(c.in)).toBe(c.displayName);
  });
  it.each(fixture.passports)('passport $in', (c: any) => {
    expect(normalizePassport(c.in)).toBe(c.normalized);
    expect(isPlausiblePassport(c.in)).toBe(c.plausible);
  });
});

const key = (o: Record<string, unknown>): string => JSON.stringify(o, Object.keys(o).sort());

describe('shared fixture: cleansing scenarios', () => {
  it.each(fixture.cleansing.map((c: any) => [c.name, c]))('%s', (_name: string, c: any) => {
    const cleanser = new Cleanser({
      settings: c.settings, tourEnd: c.tourEnd, requiredFields: c.requiredFields as ParticipantField[],
      today: new Date(`${c.today}T00:00:00Z`),
    });
    const ps = c.participants as Participant[];
    const report = cleanser.run(ps);
    expect(report.changes).toEqual(c.expected.changes);
    // ties between issues of the same severity and name come out in no fixed order in Swift: compare as sorted lists
    const norm = (list: any[]) => list.map((i) => key(i)).sort();
    expect(norm(report.issues)).toEqual(norm(c.expected.issues));
    // ordered by severity, then name, both descending
    const rank = { info: 0, warning: 1, error: 2 } as const;
    for (let i = 1; i < report.issues.length; i++) {
      const a = report.issues[i - 1], b = report.issues[i];
      expect(rank[a.severity] > rank[b.severity] || (rank[a.severity] === rank[b.severity] && a.participantName >= b.participantName)).toBe(true);
    }
    const problems: Record<string, PassportProblem[]> = {};
    for (const p of ps) problems[p.id] = cleanser.passportProblems(p);
    expect(problems).toEqual(c.expected.passportProblems);
    expect(iso(cleanser.passportValidUntil)).toBe(c.expected.passportValidUntil);
  });
});

// MARK: Port of CleansingTests in Tests/StudyToursCoreTests/CoreTests.swift

describe('cleansing (ported Swift tests)', () => {
  const today = new Date('2026-06-01T00:00:00Z');
  const cleanser = (required: ParticipantField[] = []) => new Cleanser({ settings: { defaultCountryCallingCode: '+49' }, tourEnd: '2026-09-30', requiredFields: required, today });

  it('names', () => {
    expect(normalizeName('  JANE   DOE ')).toBe('Jane Doe');
    expect(normalizeName('anna von der heide')).toBe('Anna von der Heide');
    expect(normalizeName("MARIE-CLAIRE O'NEIL")).toBe("Marie-Claire O'Neil");
    expect(normalizeName('McDonald')).toBe('McDonald'); // mixed case untouched
  });

  it('phone strips invisible characters', () => {
    expect(normalizePhone('‪+49 1522 0000000‬', '+49')).toBe('+4915220000000');
    expect(normalizePhone('0176 123 45678', '+49')).toBe('+4917612345678');
    expect(normalizePhone('0036 30 123 4567', '+49')).toBe('+36301234567');
    expect(normalizePhone('123', '+49')).toBeNull();
  });

  it('dates', () => {
    expect(isoDate('03.04.1990')).toBe('1990-04-03');
    expect(isoDate('1990-04-03')).toBe('1990-04-03');
    expect(displayDate('1990-04-03')).toBe('03.04.1990');
    expect(parseDate('not a date')).toBeNull();
  });

  it('countries', () => {
    expect(normalizeCountry('Deutschland')).toBe('Germany');
    expect(normalizeCountry('german')).toBe('Germany');
    expect(normalizeCountry('HU')).toBe('Hungary');
    expect(normalizeCountry('USA')).toBe('United States of America'); // org picklist value
    expect(normalizeCountry('Turkey')).toBe('Türkiye');
    expect(normalizeCountry('Tschechien')).toBe('Czechia');
    expect(ORG_COUNTRIES).toContain(normalizeCountry('deutsch'));
    // every country input must end up as a valid (restricted) picklist value
    for (const input of ['UK', 'Großbritannien', 'Vietnam', 'South Korea', 'Russia', 'Bosnia & Herzegovina', 'Ivory Coast']) {
      const v = normalizeCountry(input);
      expect(v !== null && ORG_COUNTRIES.includes(v), `${input} -> ${v}`).toBe(true);
    }
    // and every org value maps to itself
    for (const v of ORG_COUNTRIES) expect(normalizeCountry(v)).toBe(v);
    expect(normalizeCountry('Atlantis')).toBeNull();
  });

  const doc = (id: string, expiry: string, number = 'X'): Participant => ({
    id, values: { firstName: 'Jane', lastName: 'Doe', birthDate: '1990-01-01', nationality: 'Germany', identificationType: 'Passport', passportNumber: number, passportExpiry: expiry, passportIssuingCountry: 'Germany' },
  });

  it('passport must be valid until one week after the tour', () => {
    const c = cleanser();
    expect(c.passportProblems(doc('ok', '2026-10-07'))).toEqual([]);
    expect(c.passportProblems(doc('short', '2026-10-06'))).toEqual([{ kind: 'notValidLongEnough', date: '2026-10-06' }]);
    expect(c.passportProblems(doc('old', '2026-05-01'))).toEqual([{ kind: 'expired', date: '2026-05-01' }]);
    // presence only: any number format is accepted, no correction proposed
    expect(c.passportProblems(doc('odd', '2030-01-01', 'a-1'))).toEqual([]);
    expect(c.run([doc('odd', '2030-01-01', 'a-1')]).changes.filter((x) => x.field === 'passportNumber')).toEqual([]);
    // missing and unreadable fields are reported
    const missing = doc('m', 'soon');
    missing.values.passportIssuingCountry = '';
    const kinds = c.passportProblems(missing).map((p) => JSON.stringify(p)).sort();
    expect(kinds).toEqual([JSON.stringify({ kind: 'missing', field: 'passportIssuingCountry' }), JSON.stringify({ kind: 'unreadable', field: 'passportExpiry' })].sort());
  });

  it('reports required fields and proposes changes', () => {
    const p: Participant = { id: 'L1', values: { firstName: 'JANE', lastName: 'DOE', email: ' Jane.Doe@Example.com ', birthDate: '03.04.1990' } };
    const r = cleanser(['passportNumber']).run([p]);
    expect(r.changes.some((c) => c.field === 'firstName' && c.newValue === 'Jane')).toBe(true);
    expect(r.changes.some((c) => c.field === 'email' && c.newValue === 'jane.doe@example.com')).toBe(true);
    expect(r.changes.some((c) => c.field === 'birthDate' && c.newValue === '1990-04-03')).toBe(true);
    expect(r.issues.some((i) => i.field === 'passportNumber' && i.severity === 'error')).toBe(true);
  });

  it('finds duplicates', () => {
    const a: Participant = { id: 'L1', values: { firstName: 'Jane', lastName: 'Doe', email: 'jane@example.com' } };
    const b: Participant = { id: 'L2', values: { firstName: 'Jäne', lastName: 'DOE', email: 'JANE@example.com' } };
    const issues = cleanser().run([a, b]).issues.filter((i) => i.message.includes('duplicate'));
    expect(new Set(issues.map((i) => i.participantId))).toEqual(new Set(['L1', 'L2']));
  });
});

describe('cleansing details', () => {
  it('has the desktop default for required fields', () => {
    expect(DEFAULT_REQUIRED_FIELDS).toEqual(['lastName', 'firstName', 'birthDate', 'nationality', 'passportNumber']);
  });

  it('names a member', () => {
    expect(memberName({ id: 'x', values: {} })).toBe('(no name)');
    expect(memberName({ id: 'x', values: { firstName: 'Jane', lastName: 'Doe' } })).toBe('Jane Doe');
  });

  it('turns two-digit years around the current date (the year 00 is the only one that reaches that format)', () => {
    expect(isoDate('3.4.00', new Date('2026-12-15T00:00:00Z'))).toBe('2000-04-03');
  });

  it('adds days across month ends and the 1582 reform', () => {
    expect(iso(addDays({ y: 2026, m: 7, d: 31 }, 7))).toBe('2026-08-07');
    expect(iso(addDays({ y: 1582, m: 10, d: 4 }, 1))).toBe('1582-10-15');
  });

  it('keeps ties of the report stable and puts errors first', () => {
    const r = new Cleanser({ settings: { defaultCountryCallingCode: '+49' }, tourEnd: '2026-09-30', requiredFields: ['firstName'] })
      .run([{ id: 'a', values: { lastName: 'Only' } }, { id: 'b', values: { firstName: 'Zed', lastName: 'Zulu', phone: '1' } }]);
    expect(r.issues[0].severity).toBe('error');
    expect(r.issues.at(-1)!.severity).toBe('warning');
  });
});
