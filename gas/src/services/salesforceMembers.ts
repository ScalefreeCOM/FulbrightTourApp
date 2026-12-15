import { AppError, HttpError } from '../platform';
import { DEFAULT_SCRUB, FIELD_INFO, PARTICIPANT_FIELDS, isDateField, isPassportData } from '../core/types';
import type { Participant, ParticipantField } from '../core/types';
import { dayOfDate, iso } from '../core/dates';
import { fieldNames } from './salesforceProgram';
import type { SalesforceClient } from './salesforce';

/**
 * Program members (Salesforce Leads linked to the program by a CampaignMember) and the data-protection deletion.
 * Port of the member parts of Sources/StudyToursCore/Services/SalesforceClient.swift. Member data only ever lives in
 * memory for the request; nothing here logs it.
 */

type Row = Record<string, any>;

const esc = (s: string): string => s.replace(/\\/g, '\\\\').replace(/'/g, "\\'");

/** Lead API names of the participant fields (from the mapping). */
export function leadFieldName(sf: SalesforceClient, f: ParticipantField): string {
  return sf.mapping.memberField(f);
}

/** Participant fields whose Lead field exists in the org (a field may not be deployed yet). */
export function availableFields(sf: SalesforceClient): ParticipantField[] {
  const names = fieldNames(sf, 'Lead');
  return PARTICIPANT_FIELDS.filter((f) => names.has(leadFieldName(sf, f)));
}

/**
 * Attendees = members of the program whose attendance status is "Attending" (Invited/Applied/Cancelled excluded).
 * The one definition used for the count, the member list and the data checks (`attendingMembers` in the desktop app).
 */
export function attendingSubquery(sf: SalesforceClient, programId: string): string {
  const m = sf.mapping;
  return `SELECT LeadId FROM CampaignMember WHERE CampaignId = '${esc(programId)}' AND LeadId != null AND ${m.get('programMember.attendanceStatus')} = '${esc(m.get('programMember.attendingValue'))}'`;
}

/** All members of the program, whatever their attendance status. */
export function allMembersSubquery(programId: string): string {
  return `SELECT LeadId FROM CampaignMember WHERE CampaignId = '${esc(programId)}' AND LeadId != null`;
}

function toParticipant(sf: SalesforceClient, row: Row, fields: ParticipantField[]): Participant {
  const values: Participant['values'] = {};
  for (const f of fields) {
    const v = row[leadFieldName(sf, f)];
    if (typeof v === 'string') values[f] = v;
    else if (typeof v === 'number') values[f] = String(v);
  }
  return { id: String(row.Id ?? ''), values };
}

function selectList(sf: SalesforceClient, fields: ParticipantField[]): string {
  return ['Id', ...fields.map((f) => leadFieldName(sf, f))].join(', ');
}

/** The attending members of the program (unconverted Leads), sorted by last name. */
export function loadAttendees(sf: SalesforceClient, programId: string): { participants: Participant[]; fields: ParticipantField[] } {
  if (!programId) throw new AppError('Select the tour\'s program first.');
  const fields = availableFields(sf);
  const rows = sf.query(`SELECT ${selectList(sf, fields)} FROM Lead WHERE IsConverted = false AND Id IN (${attendingSubquery(sf, programId)}) ORDER BY ${leadFieldName(sf, 'lastName')}`);
  return { participants: rows.map((r) => toParticipant(sf, r, fields)), fields };
}

/** Number of attendees. */
export function memberCount(sf: SalesforceClient, programId: string): number {
  return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN (${attendingSubquery(sf, programId)})`);
}

/** Attendees with at least one empty identity-document field. */
export function incompletePassportCount(sf: SalesforceClient, programId: string): number {
  const fields = availableFields(sf).filter(isPassportData).map((f) => leadFieldName(sf, f));
  if (fields.length === 0 || !programId) return 0;
  const anyEmpty = fields.map((f) => `${f} = null`).join(' OR ');
  return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND (${anyEmpty}) AND Id IN (${attendingSubquery(sf, programId)})`);
}

/** Members of the program (any attendance status, unconverted) with their current values, for checking write-backs. */
export function loadProgramMembers(sf: SalesforceClient, programId: string): Map<string, Participant> {
  const fields = availableFields(sf);
  const rows = sf.query(`SELECT ${selectList(sf, fields)} FROM Lead WHERE IsConverted = false AND Id IN (${allMembersSubquery(programId)})`);
  return new Map(rows.map((r) => { const p = toParticipant(sf, r, fields); return [p.id, p] as [string, Participant]; }));
}

export function programMemberCount(sf: SalesforceClient, programId: string): number {
  return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN (${allMembersSubquery(programId)})`);
}

const anyFilled = (sf: SalesforceClient, fields: ParticipantField[]): string =>
  '(' + fields.map((f) => `${leadFieldName(sf, f)} != null`).join(' OR ') + ')';

/** All members of the program with data in these fields, whatever their attendance status (for the deletion). */
export function programLeadIdsWithData(sf: SalesforceClient, programId: string, fields: ParticipantField[]): string[] {
  if (fields.length === 0 || !programId) return [];
  return sf.query(`SELECT Id FROM Lead WHERE IsConverted = false AND ${anyFilled(sf, fields)} AND Id IN (${allMembersSubquery(programId)})`).map((r) => String(r.Id));
}

export function leadIdsWithData(sf: SalesforceClient, fields: ParticipantField[]): string[] {
  if (fields.length === 0) return [];
  return sf.query(`SELECT Id FROM Lead WHERE IsConverted = false AND ${anyFilled(sf, fields)}`).map((r) => String(r.Id));
}

export function convertedLeadCountWithData(sf: SalesforceClient, fields: ParticipantField[]): number {
  if (fields.length === 0) return 0;
  return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = true AND ${anyFilled(sf, fields)}`);
}

/** True if the signed-in user has "Modify All Data" (via profile or permission set). */
export function hasModifyAllData(sf: SalesforceClient): boolean {
  const info = sf.call('GET', '/services/oauth2/userinfo') as Row | null;
  const uid = info?.user_id;
  if (typeof uid !== 'string') return false;
  return sf.count(`SELECT COUNT() FROM PermissionSetAssignment WHERE AssigneeId = '${esc(uid)}' AND PermissionSet.PermissionsModifyAllData = true`) > 0;
}

export interface UpdateResult { id: string; success: boolean; message: string }

/** Updates Lead fields; `null` clears a field. Batches of 200. */
export function updateLeads(sf: SalesforceClient, updates: Map<string, Partial<Record<ParticipantField, string | null>>>): UpdateResult[] {
  const records = [...updates].map(([id, fields]) => {
    const out: Row = {};
    for (const [f, v] of Object.entries(fields)) out[leadFieldName(sf, f as ParticipantField)] = v ?? null;
    return { id, fields: out };
  });
  return sf.updateMany('Lead', records).map((r) => ({ id: r.id, success: r.success, message: r.error ?? '' }));
}

/** Creates completed Tasks in bulk. Returns the number created. */
export function createTasks(sf: SalesforceClient, tasks: Row[]): number {
  return sf.createMany('Task', tasks).filter((r) => r.id !== null).length;
}

/** The data-protection record on the member (same Subject, status and wording as the desktop app). */
export function dataProtectionTask(sf: SalesforceClient, leadId: string, fields: ParticipantField[], scope: string, date: Date): Row {
  const m = sf.mapping;
  return {
    WhoId: leadId,
    Subject: 'Data protection: passport data deleted',
    Description: `Cleared fields: ${fields.map((f) => FIELD_INFO[f].label).join(', ')}.\nScope: ${scope}.\nDeleted by the Fulbright Study Tours app.`,
    Status: m.get('task.completedValue'),
    Priority: m.get('task.priorityValue'),
    ActivityDate: iso(dayOfDate(date)),
  };
}

export interface DeletionResult { cleared: number; failed: number; auditTasks: number; auditError?: string; convertedSkipped?: number }

/** Clears `fields` on the given Leads and writes the audit Task on each member that was cleared. */
function clearAndAudit(sf: SalesforceClient, ids: string[], fields: ParticipantField[], scope: string): DeletionResult {
  const updates = new Map(ids.map((id) => [id, Object.fromEntries(fields.map((f) => [f, null]))] as [string, Partial<Record<ParticipantField, string | null>>]));
  const results = updateLeads(sf, updates);
  const done = results.filter((r) => r.success);
  const now = sf.platform.now();
  const out: DeletionResult = { cleared: done.length, failed: results.length - done.length, auditTasks: 0 };
  try {
    out.auditTasks = createTasks(sf, done.map((r) => dataProtectionTask(sf, r.id, fields, scope, now)));
  } catch (e) {
    // the data is gone either way: report that the audit records are missing instead of failing the whole run
    out.auditError = e instanceof HttpError ? e.detail : 'The audit records could not be created.';
  }
  return out;
}

/** Clears the fixed set of personal-data fields on ALL members of the program, whatever their attendance status. */
export function deleteProgramData(sf: SalesforceClient, programId: string, programName: string): DeletionResult {
  const fields = DEFAULT_SCRUB;
  const ids = programLeadIdsWithData(sf, programId, fields);
  return clearAndAudit(sf, ids, fields, `Program ${programName}`);
}

/** Admin only: clears the same fields on every (unconverted) Lead in the org. */
export function deleteOrgData(sf: SalesforceClient): DeletionResult {
  if (!hasModifyAllData(sf)) throw new AppError('Only database administrators (Modify All Data) can run the deletion for all members.');
  const fields = DEFAULT_SCRUB;
  const ids = leadIdsWithData(sf, fields);
  const out = clearAndAudit(sf, ids, fields, 'Org-wide deletion by an administrator');
  out.convertedSkipped = convertedLeadCountWithData(sf, fields);
  return out;
}

// MARK: Write-back of cleansing corrections

export interface MemberChange { participantId: string; field: string; newValue: string; oldValue?: string }

/** Salesforce accepts dates from 1700-01-01 to 4000-12-31. */
const SF_YEAR_MIN = 1700, SF_YEAR_MAX = 4000;

/** What gets written for one change: the value (null clears), or the reason it cannot be written. */
export function prepareValue(field: ParticipantField, newValue: string, parse: (s: string) => { y: number; m: number; d: number } | null): { value: string | null } | { error: string } {
  if (newValue.trim() === '') return { value: null };
  if (!isDateField(field)) return { value: newValue };
  const d = parse(newValue);
  if (!d) return { error: `${FIELD_INFO[field].label} is not a valid date.` };
  if (d.y < SF_YEAR_MIN || d.y > SF_YEAR_MAX) return { error: `${FIELD_INFO[field].label} is outside the years the database accepts (${SF_YEAR_MIN} to ${SF_YEAR_MAX}).` };
  return { value: iso(d) };
}
