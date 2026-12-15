import { PARTICIPANT_FIELDS, FIELD_INFO, isDateField, isPassportData, pv } from './types';
import type { CleansingReport, DataIssue, FieldChange, IssueSeverity, Participant, ParticipantField } from './types';
import { addDays, compareDays, dayOfDate, iso, parseDate, yearsBetween } from './dates';
import type { Day } from './dates';
import { normalizeCountry } from './countries';
import { isValidEmail } from './email';
import { normalizeName } from './names';
import { normalizePhone } from './phone';
import { canonEq, clean, compareStrings, fold, lower, trimBlanks } from './text';

/**
 * Rule-based cleansing and validation of participant (Lead) data. Port of `Cleanser` in
 * Sources/StudyToursCore/Logic/Cleansing.swift; the shared fixture test-fixtures/cleansing.json keeps both in step.
 */

export interface CleansingSettings { defaultCountryCallingCode: string }

/** The fields a host needs by default (`ParticipantField.defaultHostExport` in the desktop app). */
export const DEFAULT_REQUIRED_FIELDS: ParticipantField[] = ['lastName', 'firstName', 'birthDate', 'nationality', 'passportNumber'];

export type PassportProblem =
  | { kind: 'missing'; field: ParticipantField }
  | { kind: 'unreadable'; field: ParticipantField }
  | { kind: 'expired'; date: string }
  | { kind: 'notValidLongEnough'; date: string };

const SEVERITY: Record<IssueSeverity, number> = { info: 0, warning: 1, error: 2 };

/** The name shown for a member: first and last name, "(no name)" when both are empty (Swift trims blanks only). */
export function memberName(p: Participant): string {
  const n = trimBlanks(`${pv(p, 'firstName')} ${pv(p, 'lastName')}`);
  return n === '' ? '(no name)' : n;
}

export interface CleanserOptions {
  settings: CleansingSettings;
  /** Last day of the program, "YYYY-MM-DD". */
  tourEnd: string;
  /** Fields required by at least one host: missing values are reported. */
  requiredFields: readonly ParticipantField[];
  /** "Now" for the expiry check and two-digit years (injectable for tests). */
  today?: Date;
}

export class Cleanser {
  private readonly settings: CleansingSettings;
  private readonly requiredFields: readonly ParticipantField[];
  private readonly today: Date;
  readonly tourEnd: Day;

  constructor(opts: CleanserOptions) {
    const end = parseDate(opts.tourEnd);
    if (!end) throw new Error('Cleanser: the tour end date is not a date');
    this.tourEnd = end;
    this.settings = opts.settings;
    this.requiredFields = opts.requiredFields;
    this.today = opts.today ?? new Date();
  }

  /** Identity documents must be valid until the last day of the program plus one week. */
  get passportValidUntil(): Day { return addDays(this.tourEnd, 7); }

  private parse(s: string): Day | null { return parseDate(s, this.today); }

  /**
   * Problems with a member's identity-document data. Values are only checked for being present (no format judgement on
   * numbers), plus whether dates can be read and the document is valid long enough.
   */
  passportProblems(p: Participant): PassportProblem[] {
    const out: PassportProblem[] = [];
    for (const f of PARTICIPANT_FIELDS) {
      if (!isPassportData(f)) continue;
      if (pv(p, f) === '') out.push({ kind: 'missing', field: f });
      else if (isDateField(f) && this.parse(pv(p, f)) === null) out.push({ kind: 'unreadable', field: f });
    }
    const exp = this.parse(pv(p, 'passportExpiry'));
    if (exp) {
      if (compareDays(exp, dayOfDate(this.today)) < 0) out.push({ kind: 'expired', date: iso(exp) });
      else if (compareDays(exp, this.passportValidUntil) < 0) out.push({ kind: 'notValidLongEnough', date: iso(exp) });
    }
    return out;
  }

  run(participants: Participant[]): CleansingReport {
    const report: CleansingReport = { changes: [], issues: [] };
    const cleaned: Participant[] = [];
    for (const p of participants) {
      const c: Participant = { id: p.id, values: { ...p.values } };
      for (const field of PARTICIPANT_FIELDS) {
        const old = pv(p, field);
        if (old === '') continue;
        const n = this.normalize(field, old);
        if (n && !canonEq(n[0], old)) {
          report.changes.push({ participantId: p.id, participantName: memberName(p), field, oldValue: old, newValue: n[0], reason: n[1] });
          c.values[field] = n[0];
        }
      }
      report.issues.push(...this.validate(c));
      cleaned.push(c);
    }
    report.issues.push(...this.duplicates(cleaned));
    report.issues.sort((a, b) => SEVERITY[b.severity] - SEVERITY[a.severity] || compareStrings(b.participantName, a.participantName));
    return report;
  }

  // MARK: Normalisation

  /** The corrected value and why, or null when the field is taken as entered. */
  normalize(field: ParticipantField, value: string): [string, string] | null {
    const v = clean(value);
    switch (field) {
      case 'firstName': case 'lastName': case 'emergencyContact': {
        const n = normalizeName(v);
        return [n, n === v ? 'Whitespace' : 'Capitalisation'];
      }
      case 'email':
        return [lower(v).split(' ').join(''), 'Lower-case email'];
      case 'phone': case 'emergencyPhone': {
        const p = normalizePhone(v, this.settings.defaultCountryCallingCode);
        return p === null ? [v, 'Whitespace'] : [p, 'International phone format'];
      }
      case 'birthDate': case 'passportExpiry': {
        const d = this.parse(v);
        return d === null ? [v, 'Whitespace'] : [iso(d), 'ISO date (YYYY-MM-DD)'];
      }
      case 'nationality': case 'passportIssuingCountry': {
        const c = normalizeCountry(v);
        return c === null ? [v, 'Whitespace'] : [c, 'Standard country name'];
      }
      case 'passportNumber':
        return null; // taken as entered: no format changes or judgement
      case 'identificationType': {
        const l = lower(v);
        if (l.includes('pass') || l.includes('reisepass')) return ['Passport', 'Org picklist value'];
        if (l.includes('id') || l.includes('ausweis') || l.includes('personal')) return ['National/Personal ID card', 'Org picklist value'];
        return [v, 'Whitespace'];
      }
      case 'organization': case 'title': case 'dietary':
        return [v, 'Whitespace'];
    }
  }

  // MARK: Validation

  validate(p: Participant): DataIssue[] {
    const out: DataIssue[] = [];
    const name = memberName(p);
    const add = (field: ParticipantField | undefined, severity: IssueSeverity, message: string) => {
      out.push({ participantId: p.id, participantName: name, ...(field ? { field } : {}), severity, message });
    };
    const label = (f: ParticipantField) => FIELD_INFO[f].label;

    for (const f of [...this.requiredFields].sort()) {
      if (pv(p, f) === '' && !isPassportData(f)) add(f, 'error', `${label(f)} is missing (required by a host)`);
    }
    if (pv(p, 'email') !== '' && !isValidEmail(pv(p, 'email'))) add('email', 'error', 'Email address looks invalid');
    if (pv(p, 'phone') !== '' && normalizePhone(pv(p, 'phone'), this.settings.defaultCountryCallingCode) === null) {
      add('phone', 'warning', 'Phone number could not be converted to international format');
    }
    const b = this.parse(pv(p, 'birthDate'));
    if (b) {
      const age = yearsBetween(b, this.tourEnd);
      if (age < 16 || age > 100) add('birthDate', 'warning', `Unusual age (${age}) — check date of birth`);
    }
    for (const f of ['nationality', 'passportIssuingCountry'] as ParticipantField[]) {
      if (pv(p, f) !== '' && normalizeCountry(pv(p, f)) === null) add(f, 'warning', `Unknown country "${pv(p, f)}"`);
    }
    // identity document: every field present, dates readable, valid until one week after the tour
    for (const problem of this.passportProblems(p)) {
      switch (problem.kind) {
        case 'missing': add(problem.field, 'error', `${label(problem.field)} is missing`); break;
        case 'unreadable': add(problem.field, 'error', `${label(problem.field)} is not a valid date`); break;
        case 'expired': add('passportExpiry', 'error', `Passport/ID expired on ${problem.date}`); break;
        case 'notValidLongEnough':
          add('passportExpiry', 'error', `Passport/ID expires on ${problem.date} — must be valid until at least ${iso(this.passportValidUntil)} (one week after the tour)`);
          break;
      }
    }
    return out;
  }

  duplicates(ps: Participant[]): DataIssue[] {
    const out: DataIssue[] = [];
    const groups = (key: (p: Participant) => string | null): Participant[][] => {
      const m = new Map<string, Participant[]>();
      for (const p of ps) {
        const k = key(p);
        if (k === null) continue;
        const nk = k.normalize('NFC');
        const list = m.get(nk);
        if (list) list.push(p); else m.set(nk, [p]);
      }
      return [...m.values()].filter((g) => g.length > 1);
    };
    const seen = new Set<string>();
    const byEmail = groups((p) => (pv(p, 'email') === '' ? null : lower(pv(p, 'email'))));
    const byName = groups((p) => {
      const n = fold(`${pv(p, 'firstName')} ${pv(p, 'lastName')}`);
      return trimBlanks(n) === '' ? null : `${n}|${pv(p, 'birthDate')}`;
    });
    const all: [Participant[], string][] = [...byEmail.map((g) => [g, 'same email'] as [Participant[], string]),
      ...byName.map((g) => [g, 'same name and birth date'] as [Participant[], string])];
    for (const [g, why] of all) {
      for (const p of g) {
        const others = g.filter((o) => o.id !== p.id).map(memberName).join(', ');
        const key = p.id + why;
        if (seen.has(key)) continue;
        seen.add(key);
        out.push({ participantId: p.id, participantName: memberName(p), severity: 'warning', message: `Possible duplicate (${why}) of member ${others} — merge in the database` });
      }
    }
    return out;
  }
}

