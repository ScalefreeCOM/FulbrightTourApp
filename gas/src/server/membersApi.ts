import { AppError } from '../platform';
import { PARTICIPANT_FIELDS } from '../core/types';
import type { CleansingReport, Participant, ParticipantField } from '../core/types';
import { Cleanser, DEFAULT_REQUIRED_FIELDS } from '../core/cleansing';
import { addDays, compareDays, dayOfDate, iso, parseDate } from '../core/dates';
import { compareStrings } from '../core/text';
import { loadProgram } from '../services/salesforceProgram';
import {
  availableFields, deleteOrgData, deleteProgramData, incompletePassportCount, loadAttendees, loadProgramMembers, memberCount,
  prepareValue, programLeadIdsWithData, programMemberCount, updateLeads,
} from '../services/salesforceMembers';
import type { MemberChange } from '../services/salesforceMembers';
import { DEFAULT_SCRUB, isPassportData } from '../core/types';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';

/**
 * Registration & data quality (phase 3), the attendance list (phase 5) and the passport-data deletion (phase 6).
 * Member data goes to the page and to Salesforce only: it is never logged, cached or put in an error message.
 */

/** Salesforce ids are 15 or 18 letters and digits; anything else is refused before it gets near a query. */
const programId = (args: any): string => {
  const id = need(args, 'programId');
  if (!/^[A-Za-z0-9]{15,18}$/.test(id)) throw new Error('Missing or invalid argument "programId"');
  return id;
};

/** Fields the hosts need by default (the desktop app uses the same list until hosts are configured). */
function cleanserFor(ctx: Ctx, end: string): Cleanser {
  return new Cleanser({
    settings: { defaultCountryCallingCode: ctx.config.defaultCountryCallingCode },
    tourEnd: end, requiredFields: DEFAULT_REQUIRED_FIELDS, today: ctx.platform.now(),
  });
}

function tourEnd(end: string | undefined): string {
  if (!end || !parseDate(end)) throw new AppError('The program has no end date yet (it is needed to check that passports are valid long enough). Set it on the program in Salesforce.');
  return end;
}

export interface MembersLoad {
  participants: Participant[];
  report: CleansingReport;
  counts: { attending: number; incompletePassports: number };
}

/** Attendees with at least one empty identity-document field, counted from the loaded values. */
function incompleteIn(participants: Participant[], fields: ParticipantField[]): number {
  const passportFields = fields.filter(isPassportData);
  if (passportFields.length === 0) return 0;
  return participants.filter((p) => passportFields.some((f) => (p.values[f] ?? '') === '')).length;
}

const sortedByLastName = (ps: Participant[]): Participant[] =>
  [...ps].sort((a, b) => compareStrings(a.values.lastName ?? '', b.values.lastName ?? ''));

/** The deletion is available from the day after the program's last day (as in the desktop app). */
function requireTourOver(ctx: Ctx, end: string): void {
  const last = parseDate(tourEnd(end))!;
  if (compareDays(dayOfDate(ctx.platform.now()), addDays(last, 1)) < 0) {
    throw new AppError(`Deleting passport data is available from the day after the last day of the tour (${iso(addDays(last, 1))}).`);
  }
}

export const membersApi: HandlerMap = {
  /** Attending members of the program, cleansed and checked. Nothing is written. */
  loadMembers: (ctx, args): MembersLoad => {
    const id = programId(args);
    const program = loadProgram(ctx.sf, id);
    const { participants, fields } = loadAttendees(ctx.sf, id);
    const report = cleanserFor(ctx, tourEnd(program.end)).run(participants);
    ctx.platform.log(`loadMembers: ${participants.length} members, ${report.changes.length} changes, ${report.issues.length} issues`);
    return { participants, report, counts: { attending: participants.length, incompletePassports: incompleteIn(participants, fields) } };
  },

  /**
   * Writes the chosen corrections to the Leads. Every member must belong to the program. A change may carry the value
   * it was proposed for (`oldValue`); if the member was edited meanwhile (e.g. in the desktop app) nothing is written
   * for that member. The result is per member: `updated` members written, `failed` with a readable reason.
   */
  applyMemberChanges: (ctx, args) => {
    const id = programId(args);
    const changes = need<MemberChange[]>(args, 'changes', 'array');
    const sf = ctx.sf;
    const members = loadProgramMembers(sf, id);
    const available = new Set(availableFields(sf));
    const now = ctx.platform.now();
    const failed = new Map<string, string>();
    const updates = new Map<string, Partial<Record<ParticipantField, string | null>>>();

    for (const c of changes) {
      const pid = typeof c?.participantId === 'string' ? c.participantId : '';
      if (failed.has(pid)) continue;
      const member = members.get(pid);
      if (!member) { failed.set(pid, 'This member is not in the program (or was converted).'); continue; }
      const field = c.field as ParticipantField;
      if (!PARTICIPANT_FIELDS.includes(field) || !available.has(field)) { failed.set(pid, 'Unknown or not deployed field.'); continue; }
      if (typeof c.newValue !== 'string') { failed.set(pid, 'Missing value.'); continue; }
      if (typeof c.oldValue === 'string' && c.oldValue !== (member.values[field] ?? '')) {
        failed.set(pid, 'Changed in the database since it was loaded. Load the members again.');
        continue;
      }
      const prepared = prepareValue(field, c.newValue, (s) => parseDate(s, now));
      if ('error' in prepared) { failed.set(pid, prepared.error); continue; }
      const entry = updates.get(pid) ?? {};
      entry[field] = prepared.value;
      updates.set(pid, entry);
    }
    // all or nothing per member: a member with a problem in one change is left untouched
    for (const pid of failed.keys()) updates.delete(pid);

    let updated = 0;
    if (updates.size > 0) {
      for (const r of updateLeads(sf, updates)) {
        if (r.success) updated++; else failed.set(r.id, r.message || 'The database refused the change.');
      }
    }
    ctx.platform.log(`applyMemberChanges: ${updated} updated, ${failed.size} failed`);
    return { updated, failed: [...failed].map(([participantId, message]) => ({ participantId, message })) };
  },

  memberCounts: (ctx, args) => {
    const id = programId(args);
    return { attending: memberCount(ctx.sf, id), incompletePassports: incompletePassportCount(ctx.sf, id) };
  },

  /** What the deletion would touch: members of the program, and how many of them still hold data in the fields. */
  previewDeletion: (ctx, args) => {
    const id = programId(args);
    return { members: programMemberCount(ctx.sf, id), withData: programLeadIdsWithData(ctx.sf, id, DEFAULT_SCRUB).length };
  },

  /** Clears the fixed fields on ALL members of the program and writes the audit Task on each cleared member. */
  runDeletion: (ctx, args) => {
    const id = programId(args);
    const program = loadProgram(ctx.sf, id);
    requireTourOver(ctx, program.end);
    const result = deleteProgramData(ctx.sf, id, program.name);
    ctx.platform.log(`runDeletion: ${result.cleared} cleared, ${result.failed} failed, ${result.auditTasks} audit tasks`);
    return result;
  },

  /** Administrators only (Modify All Data): the same deletion on every member in the database. */
  runOrgDeletion: (ctx) => {
    const result = deleteOrgData(ctx.sf);
    ctx.platform.log(`runOrgDeletion: ${result.cleared} cleared, ${result.failed} failed, ${result.auditTasks} audit tasks`);
    return result;
  },

  /**
   * The attendance sheet of the desktop app ("Export attendance list"): attendees sorted by last name with a column per
   * tour day to tick off. The page turns it into a CSV; `includeEmergency` adds the emergency contact columns.
   */
  attendanceList: (ctx, args) => {
    const id = programId(args);
    const program = loadProgram(ctx.sf, id);
    const { participants } = loadAttendees(ctx.sf, id);
    const withEmergency = args?.includeEmergency === true;
    const sorted = sortedByLastName(participants);
    const headers = ['No.', 'Last name', 'First name', 'Organization', 'Phone', ...(withEmergency ? ['Emergency contact', 'Emergency phone'] : []), 'Day 1', 'Day 2', 'Day 3', 'Day 4'];
    const rows = sorted.map((p, i) => [
      String(i + 1), p.values.lastName ?? '', p.values.firstName ?? '', p.values.organization ?? '', p.values.phone ?? '',
      ...(withEmergency ? [p.values.emergencyContact ?? '', p.values.emergencyPhone ?? ''] : []), '', '', '', '',
    ]);
    ctx.platform.log(`attendanceList: ${rows.length} attendees`);
    return { title: `${program.name} – attendance`, headers, rows };
  },
};

