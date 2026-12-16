import { AppError, HttpError } from '../platform';
import type { PhaseId, ProgramRecord, ProgramRef, TaskItem } from '../core/types';
import { PARTICIPANT_FIELDS, isPassportData } from '../core/types';
import { googleId } from '../core/config';
import type { AppConfig } from '../core/config';
import { GROUP_OBJECTS } from '../core/mapping';
import type { Mapping } from '../core/mapping';
import { DEFAULT_TASKS, dueDate, isDay, phaseFromValue, phaseValue, taskKey } from '../core/phasePlan';
import { agendaName, folderUrl, slidesUrl, tourFolderName } from '../core/driveStructure';
import { campaignFields, opportunityFields, shiftDays } from '../core/programCopy';
import type { CopyPreview, CopyResult } from '../core/programCopy';
import type { SalesforceClient } from './salesforce';
import { MIME } from './drive';
import type { Drive } from './drive';
import { fieldNames, loadProgram, setProgramLink } from './salesforceProgram';
import type { ProgramLinkKey } from './salesforceProgram';

/**
 * Setup, overview, checklist, program creation/copy and the schema check. Port of the matching parts of
 * Services/SalesforceClient.swift. Everything is synchronous; the client comes in as a parameter.
 */

type Json = Record<string, any>;

const str = (v: unknown): string => (typeof v === 'string' ? v : '');

// MARK: Validation

/** Salesforce ids: 15 or 18 letters/digits. Everything that goes into SOQL or a URL is checked with this. */
export function isSfId(s: unknown): s is string { return typeof s === 'string' && /^[A-Za-z0-9]{15}([A-Za-z0-9]{3})?$/.test(s); }

export function requireSfId(s: unknown, what = 'record'): string {
  if (!isSfId(s)) throw new AppError(`Invalid ${what} id.`);
  return s;
}

function requireDays(start: unknown, end: unknown): { start: string; end: string } {
  if (!isDay(start) || !isDay(end)) throw new AppError('Start and end must be dates (YYYY-MM-DD).');
  if (end < start) throw new AppError('The end date is before the start date.');
  return { start, end };
}

// MARK: Programs

/** Study tours = programs of type "Study Tour" with a start date, newest first (umbrella programs and mailings have none). */
export function listPrograms(sf: SalesforceClient): ProgramRef[] {
  const m = sf.mapping;
  return sf.query(`SELECT Id, Name FROM Campaign WHERE ${m.get('program.type')} = '${sf.esc(m.get('program.studyTourTypeValue'))}' AND StartDate != null ORDER BY StartDate DESC LIMIT 200`)
    .map((r) => ({ id: str(r.Id), name: str(r.Name) }));
}

/** Name, dates and city of the program. */
export function saveProgramBasics(sf: SalesforceClient, id: string, b: { name: string; start: string; end: string; city: string }): ProgramRecord {
  requireSfId(id, 'program');
  const name = b.name.trim();
  if (!name) throw new AppError('The program needs a name.');
  const { start, end } = requireDays(b.start, b.end);
  const f: Json = { Name: name.slice(0, 80), StartDate: start, EndDate: end };
  const cityField = sf.mapping.get('program.city');
  if (fieldNames(sf, 'Campaign').has(cityField)) f[cityField] = b.city.trim().slice(0, 80);
  sf.call('PATCH', `/sobjects/Campaign/${id}`, f);
  return loadProgram(sf, id);
}

/** A new Study Tour program. Returns its id. */
export function createProgram(sf: SalesforceClient, b: { name: string; start: string; end: string; city?: string }): string {
  const m = sf.mapping;
  const name = b.name.trim();
  if (!name) throw new AppError('The program needs a name.');
  const { start, end } = requireDays(b.start, b.end);
  const f: Json = { Name: name.slice(0, 80), IsActive: true, [m.get('program.type')]: m.get('program.studyTourTypeValue'), StartDate: start, EndDate: end };
  const available = fieldNames(sf, 'Campaign');
  const kb = m.get('program.knowledgeBase');
  if (available.has(kb) && sf.config.knowledgeBaseURL) f[kb] = sf.config.knowledgeBaseURL;
  const city = m.get('program.city');
  if (available.has(city) && b.city?.trim()) f[city] = b.city.trim().slice(0, 80);
  return createRecord(sf, 'Campaign', f);
}

function createRecord(sf: SalesforceClient, type: string, fields: Json): string {
  const r = sf.call('POST', `/sobjects/${type}`, fields) as Json | null;
  if (!r || typeof r.id !== 'string') throw new AppError(`The database did not return an id for the new ${type}.`);
  return r.id;
}

/** Writes one of the program's URL fields (knowledge base, folder, …). Empty clears it. */
export function setLink(sf: SalesforceClient, programId: string, key: ProgramLinkKey, url: string): void {
  requireSfId(programId, 'program');
  const u = url.trim();
  if (u !== '' && !/^https:\/\/\S+$/.test(u)) throw new AppError('The link must start with https://.');
  setProgramLink(sf, programId, key, u === '' ? undefined : u);
}

// MARK: Users

export interface UserRef { id: string; name: string; email: string }

export function activeUsers(sf: SalesforceClient): UserRef[] {
  return sf.query("SELECT Id, Name, Email FROM User WHERE IsActive = true AND UserType = 'Standard' ORDER BY Name LIMIT 500")
    .map((r) => ({ id: str(r.Id), name: str(r.Name), email: str(r.Email).toLowerCase() }));
}

export function currentUserId(sf: SalesforceClient): string | undefined {
  const r = sf.call('GET', '/services/oauth2/userinfo') as Json | null;
  return typeof r?.user_id === 'string' ? r.user_id : undefined;
}

// MARK: Checklist (Tasks on the program with the phase field)

export function checklistAvailable(sf: SalesforceClient): boolean {
  return fieldNames(sf, 'Task').has(sf.mapping.get('task.phase'));
}

const ROLE_OF_DEFAULT = new Map(DEFAULT_TASKS.map((t) => [taskKey(t.phase, t.title), t] as const));

/** Checklist items of the program (all phases, or one), by due date. The role and offset come from the default plan when the title matches. */
export function listTasks(sf: SalesforceClient, programId: string, phase?: PhaseId): TaskItem[] {
  requireSfId(programId, 'program');
  if (!checklistAvailable(sf)) return [];
  const m = sf.mapping;
  const pf = m.get('task.phase');
  const values = m.list('task.phaseValues');
  const filter = phase === undefined ? '' : ` AND ${pf} = '${sf.esc(phaseValue(values, phase))}'`;
  const rows = sf.query(`SELECT Id, Subject, ActivityDate, Status, OwnerId, Owner.Name, Description, ${pf} FROM Task WHERE WhatId = '${sf.esc(programId)}' AND ${pf} != null${filter} ORDER BY ActivityDate, Subject`);
  const out: TaskItem[] = [];
  for (const r of rows) {
    const p = phaseFromValue(values, str(r[pf]));
    if (p === undefined) continue;
    const title = str(r.Subject);
    const plan = ROLE_OF_DEFAULT.get(taskKey(p, title));
    out.push({
      id: str(r.Id), phase: p, title, role: plan?.role ?? '', offsetDays: plan?.offsetDays ?? 0,
      done: r.Status === m.get('task.completedValue'), notes: str(r.Description),
      ownerId: str(r.OwnerId) || undefined, ownerName: str(r.Owner?.Name) || undefined, dueDate: str(r.ActivityDate) || undefined,
    });
  }
  return out;
}

function taskRecord(m: Mapping, t: { phase: PhaseId; title: string; due: string; done?: boolean; notes?: string; ownerId?: string }, programId: string): Json {
  const f: Json = {
    Subject: t.title.slice(0, 255), ActivityDate: t.due, Status: t.done ? m.get('task.completedValue') : m.get('task.openValue'),
    Priority: m.get('task.priorityValue'), [m.get('task.phase')]: phaseValue(m.list('task.phaseValues'), t.phase), Description: t.notes ?? '', WhatId: programId,
  };
  if (t.ownerId) f.OwnerId = t.ownerId;
  return f;
}

export function createTask(sf: SalesforceClient, programId: string, t: { phase: PhaseId; title: string; due: string; notes?: string; ownerId?: string }): string {
  requireSfId(programId, 'program');
  if (!t.title.trim()) throw new AppError('The task needs a title.');
  if (!isDay(t.due)) throw new AppError('The due date must be a date (YYYY-MM-DD).');
  if (t.ownerId !== undefined) requireSfId(t.ownerId, 'user');
  return createRecord(sf, 'Task', taskRecord(sf.mapping, { ...t, title: t.title.trim() }, programId));
}

export interface TaskPatch { title?: string; done?: boolean; notes?: string; ownerId?: string; dueDate?: string }

export function updateTask(sf: SalesforceClient, id: string, p: TaskPatch): void {
  requireSfId(id, 'task');
  const m = sf.mapping;
  const f: Json = {};
  if (p.title !== undefined) {
    if (!p.title.trim()) throw new AppError('The task needs a title.');
    f.Subject = p.title.trim().slice(0, 255);
  }
  if (p.done !== undefined) f.Status = p.done ? m.get('task.completedValue') : m.get('task.openValue');
  if (p.notes !== undefined) f.Description = p.notes;
  if (p.ownerId !== undefined) f.OwnerId = requireSfId(p.ownerId, 'user');
  if (p.dueDate !== undefined) {
    if (!isDay(p.dueDate)) throw new AppError('The due date must be a date (YYYY-MM-DD).');
    f.ActivityDate = p.dueDate;
  }
  if (Object.keys(f).length === 0) return;
  sf.call('PATCH', `/sobjects/Task/${id}`, f);
}

export function deleteTask(sf: SalesforceClient, id: string): void {
  requireSfId(id, 'task');
  try { sf.call('DELETE', `/sobjects/Task/${id}`); } catch (e) { if (!(e instanceof HttpError && e.status === 404)) throw e; }
}

export interface ChecklistResult { created: number; existing: number; failed: string[] }

/** The default plan as Tasks on the program: due dates from the tour dates, owned by the signed-in user. Only tasks that are not there yet are created. */
export function createDefaultChecklist(sf: SalesforceClient, programId: string): ChecklistResult {
  requireSfId(programId, 'program');
  if (!checklistAvailable(sf)) {
    throw new AppError(`The checklist field ${sf.mapping.get('task.phase')} is not deployed on Task yet. Deploy the Salesforce metadata package first (salesforce/deploy.sh in the repository).`);
  }
  const p = loadProgram(sf, programId);
  if (!isDay(p.start)) throw new AppError('Set the start date of the program first.');
  const start = p.start, end = isDay(p.end) ? p.end : p.start;
  const have = new Set(listTasks(sf, programId).map((t) => taskKey(t.phase, t.title)));
  const missing = DEFAULT_TASKS.filter((t) => !have.has(taskKey(t.phase, t.title)));
  if (missing.length === 0) return { created: 0, existing: DEFAULT_TASKS.length, failed: [] };
  let owner: string | undefined;
  try { owner = currentUserId(sf); } catch { owner = undefined; }
  const records = missing.map((t) => taskRecord(sf.mapping, { phase: t.phase, title: t.title, due: dueDate({ phase: t.phase, offsetDays: t.offsetDays }, start, end), ownerId: owner }, programId));
  const res = sf.createMany('Task', records);
  const failed: string[] = [];
  res.forEach((r, i) => { if (!r.id) failed.push(`${missing[i].title}: ${r.error ?? 'failed'}`); });
  return { created: res.length - failed.length, existing: DEFAULT_TASKS.length - missing.length, failed };
}

// MARK: Tour folder (Google Drive)

const idOf = (link: string | undefined): string => {
  const id = googleId(link ?? '');
  return /^[A-Za-z0-9_-]{10,}$/.test(id) ? id : '';
};

export interface TourFolderResult { folderId: string; agendaId: string; folderUrl: string; agendaUrl: string; createdFolder: boolean; createdAgenda: boolean }

/**
 * The tour's folder (named like the program) in the shared parent folder, a copy of the agenda template inside it,
 * and both links on the program. Re-running reuses what exists (links on the program first, then same-named items).
 */
export function setUpTourFolder(sf: SalesforceClient, drive: Drive, config: AppConfig, programId: string): TourFolderResult {
  requireSfId(programId, 'program');
  const parent = idOf(config.driveParentFolderId);
  if (!parent) throw new AppError('The shared Drive folder for the tours is not set (Settings → Organisation).');
  const program = loadProgram(sf, programId);
  let createdFolder = false, createdAgenda = false;

  let folderId = idOf(program.driveFolder);
  if (!folderId) {
    const name = tourFolderName(program.name);
    const existing = drive.findChild(parent, name, MIME.folder);
    folderId = (existing ?? drive.createFolder(parent, name)).id;
    createdFolder = !existing;
  }

  let agendaId = idOf(program.agendaDocument);
  if (!agendaId) {
    const name = agendaName(program.name);
    const existing = drive.findChild(folderId, name, MIME.slides);
    if (existing) agendaId = existing.id;
    else {
      const template = idOf(config.agendaTemplateId);
      if (!template) throw new AppError('The agenda template is not set (Settings → Organisation).');
      agendaId = drive.copy(template, name, folderId).id;
      createdAgenda = true;
    }
  }

  if (!idOf(program.driveFolder)) setProgramLink(sf, programId, 'driveFolder', folderUrl(folderId));
  if (!idOf(program.agendaDocument)) setProgramLink(sf, programId, 'agendaDocument', slidesUrl(agendaId));
  return { folderId, agendaId, folderUrl: folderUrl(folderId), agendaUrl: slidesUrl(agendaId), createdFolder, createdAgenda };
}

// MARK: Overview metrics

export interface OverviewMetrics {
  /** Members of the program with Attendance Status "Attending" (null = could not be read). */
  attendees: number | null;
  /** Attendees with at least one empty identity-document field. */
  incompletePassports: number | null;
  hostVisits: { status: string; count: number }[];
  hostVisitsTotal: number | null;
}

/** Host status in study-tour terms (Opportunity stages from the mapping). */
export function hostStatusLabel(m: Mapping, stage: string): string {
  if (stage === m.get('hostVisit.stageIdentified')) return 'Identified';
  if (stage === m.get('hostVisit.stageLetterSent')) return 'Letter sent';
  if (m.list('hostVisit.stagesInDiscussion').includes(stage)) return 'In discussion';
  if (stage === m.get('hostVisit.stageConfirmed')) return 'Confirmed';
  if (stage === m.get('hostVisit.stageDeclined')) return 'Declined';
  return stage;
}

const HOST_ORDER = ['Identified', 'Letter sent', 'In discussion', 'Confirmed', 'Declined'];

function attendingMembers(sf: SalesforceClient, programId: string): string {
  const m = sf.mapping;
  return `SELECT LeadId FROM CampaignMember WHERE CampaignId = '${sf.esc(programId)}' AND LeadId != null AND ${m.get('programMember.attendanceStatus')} = '${sf.esc(m.get('programMember.attendingValue'))}'`;
}

export function overviewMetrics(sf: SalesforceClient, programId: string): OverviewMetrics {
  requireSfId(programId, 'program');
  const m = sf.mapping;
  const safe = <T>(work: () => T): T | null => { try { return work(); } catch { return null; } };
  const attendees = safe(() => sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN (${attendingMembers(sf, programId)})`));
  const incompletePassports = safe(() => {
    const available = fieldNames(sf, 'Lead');
    const fields = PARTICIPANT_FIELDS.filter(isPassportData).map((f) => m.memberField(f)).filter((f) => f && available.has(f));
    if (!fields.length) return 0;
    return sf.count(`SELECT COUNT() FROM Lead WHERE IsConverted = false AND (${fields.map((f) => `${f} = null`).join(' OR ')}) AND Id IN (${attendingMembers(sf, programId)})`);
  });
  const rows = safe(() => sf.query(`SELECT StageName, COUNT(Id) n FROM Opportunity WHERE CampaignId = '${sf.esc(programId)}' GROUP BY StageName`));
  const byStatus = new Map<string, number>();
  for (const r of rows ?? []) {
    const label = hostStatusLabel(m, str(r.StageName));
    byStatus.set(label, (byStatus.get(label) ?? 0) + Number(r.n ?? 0));
  }
  const hostVisits = [...byStatus.entries()].map(([status, count]) => ({ status, count }))
    .sort((a, b) => (HOST_ORDER.indexOf(a.status) + 100 * Number(!HOST_ORDER.includes(a.status))) - (HOST_ORDER.indexOf(b.status) + 100 * Number(!HOST_ORDER.includes(b.status))));
  return { attendees, incompletePassports, hostVisits, hostVisitsTotal: rows === null ? null : hostVisits.reduce((s, x) => s + x.count, 0) };
}

// MARK: Copy a program (next year's tour)

interface FieldInfo { name: string; createable: boolean; type: string }

function describeFields(sf: SalesforceClient, object: string): FieldInfo[] {
  const d = sf.call('GET', `/sobjects/${object}/describe`) as { fields?: Json[] };
  return (d.fields ?? []).map((f) => ({ name: str(f.name), createable: f.createable === true, type: str(f.type) }));
}

const idList = (sf: SalesforceClient, ids: string[]): string => ids.map((i) => `'${sf.esc(i)}'`).join(',');

/** What copying the program would bring over. */
export function previewProgramCopy(sf: SalesforceClient, programId: string): CopyPreview {
  requireSfId(programId, 'program');
  const id = sf.esc(programId);
  const opps = sf.query(`SELECT Id, StageName FROM Opportunity WHERE CampaignId = '${id}'`);
  const roles = sf.count(`SELECT COUNT() FROM OpportunityContactRole WHERE Opportunity.CampaignId = '${id}'`);
  const oppIds = opps.map((o) => str(o.Id)).filter(Boolean);
  let files = 0;
  for (let i = 0; i < oppIds.length; i += 200) files += sf.count(`SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId IN (${idList(sf, oppIds.slice(i, i + 200))})`);
  const statuses = sf.query(`SELECT Label FROM CampaignMemberStatus WHERE CampaignId = '${id}' ORDER BY SortOrder`).map((r) => str(r.Label)).filter(Boolean);
  return { visits: opps.length, declined: opps.filter((o) => o.StageName === sf.mapping.get('hostVisit.stageDeclined')).length, contactRoles: roles, files, memberStatuses: statuses };
}

/**
 * Copies the program (not its documents), its campaign member statuses, all host visits (also declined ones) with
 * their contact roles. Attendees, files, tasks and child campaigns are not copied.
 */
export function copyProgram(sf: SalesforceClient, sourceId: string, b: { name: string; start: string; end: string }): CopyResult {
  requireSfId(sourceId, 'program');
  const m = sf.mapping;
  const { start, end } = requireDays(b.start, b.end);
  const newName = b.name.trim();
  if (!newName) throw new AppError('The new program needs a name.');
  const sid = sf.esc(sourceId);

  const campaignInfo = describeFields(sf, 'Campaign');
  const creatable = new Set(campaignInfo.filter((f) => f.createable).map((f) => f.name));
  const readable = new Set(campaignInfo.map((f) => f.name));
  const select = [...new Set(['Id', 'Name', 'StartDate', 'ParentId', ...[...creatable].filter((f) => readable.has(f))])].sort();
  const source = sf.query(`SELECT ${select.join(', ')} FROM Campaign WHERE Id = '${sid}' LIMIT 1`)[0];
  if (!source) throw new AppError('The program to copy from was not found in the database.');
  const oldName = str(source.Name);
  if (sf.count(`SELECT COUNT() FROM Campaign WHERE Name = '${sf.esc(newName)}'`) > 0) throw new AppError(`A program named “${newName}” already exists.`);

  const result: CopyResult = { programId: '', visits: 0, contactRoles: 0, statuses: 0, failed: [] };
  result.programId = createRecord(sf, 'Campaign', campaignFields(m, { source, creatable, name: newName, start, end, knowledgeBaseURL: sf.config.knowledgeBaseURL }));

  // member statuses (Invited, Applied, Attending …): the new campaign only has the defaults
  const wanted = sf.query(`SELECT Label, SortOrder, IsDefault, HasResponded FROM CampaignMemberStatus WHERE CampaignId = '${sid}' ORDER BY SortOrder`);
  const present = new Set(sf.query(`SELECT Id, Label FROM CampaignMemberStatus WHERE CampaignId = '${sf.esc(result.programId)}'`).map((r) => str(r.Label)));
  let nextSort = 100;
  for (const s of wanted) {
    const label = str(s.Label);
    if (!label || present.has(label)) continue;
    try {
      createRecord(sf, 'CampaignMemberStatus', { CampaignId: result.programId, Label: label, HasResponded: s.HasResponded === true, SortOrder: nextSort });
      nextSort++; result.statuses++;
    } catch (e) { result.failed.push(`Member status ${label}: ${e instanceof Error ? e.message : 'failed'}`); }
  }
  const def = str(wanted.find((s) => s.IsDefault === true)?.Label);
  if (def) {
    const row = sf.query(`SELECT Id, IsDefault FROM CampaignMemberStatus WHERE CampaignId = '${sf.esc(result.programId)}' AND Label = '${sf.esc(def)}' LIMIT 1`)[0];
    if (row && row.IsDefault !== true) { try { sf.call('PATCH', `/sobjects/CampaignMemberStatus/${row.Id}`, { IsDefault: true }); } catch { /* the copy is still usable */ } }
  }

  // host visits, including declined ones, with their contact roles
  const oppInfo = describeFields(sf, 'Opportunity');
  const oppCreatable = new Set(oppInfo.filter((f) => f.createable).map((f) => f.name));
  const checkboxes = new Set(oppInfo.filter((f) => f.createable && f.type === 'boolean').map((f) => f.name));
  const oppReadable = new Set(oppInfo.map((f) => f.name));
  const oppSelect = [...new Set([...['Id', 'Name', 'StageName', 'CloseDate', 'Description'].filter((f) => oppReadable.has(f)), ...oppCreatable])].sort();
  const opps = sf.query(`SELECT ${oppSelect.join(', ')} FROM Opportunity WHERE CampaignId = '${sid}' ORDER BY Name`);
  const shift = isDay(str(source.StartDate)) ? shiftDays(str(source.StartDate), start) : 0;
  const visits = opps.filter((o) => str(o.Id)).map((o) => {
    const src: Json = { ...o }; delete src.attributes;
    return { sourceId: str(o.Id), name: str(o.Name), fields: opportunityFields(m, { source: src, creatable: oppCreatable, checkboxes, programId: result.programId, oldProgramName: oldName, newProgramName: newName, shiftDays: shift, fallbackClose: end }) };
  });

  const roleRows: Json[] = [];
  const ids = visits.map((v) => v.sourceId);
  for (let i = 0; i < ids.length; i += 200) {
    roleRows.push(...sf.query(`SELECT OpportunityId, ContactId, Role, IsPrimary FROM OpportunityContactRole WHERE OpportunityId IN (${idList(sf, ids.slice(i, i + 200))})`));
  }

  const created = sf.createMany('Opportunity', visits.map((v) => v.fields));
  const newIdFor = new Map<string, string>();
  created.forEach((r, i) => {
    if (r.id) { newIdFor.set(visits[i].sourceId, r.id); result.visits++; } else result.failed.push(`${visits[i].name}: ${r.error ?? 'failed'}`);
  });
  const roleRecords = roleRows.flatMap((r) => {
    const n = newIdFor.get(str(r.OpportunityId));
    const c = str(r.ContactId);
    if (!n || !c) return [];
    const rec: Json = { OpportunityId: n, ContactId: c, IsPrimary: r.IsPrimary === true };
    if (str(r.Role)) rec.Role = r.Role;
    return [rec];
  });
  for (const r of roleRecords.length ? sf.createMany('OpportunityContactRole', roleRecords) : []) {
    if (r.id) result.contactRoles++; else result.failed.push(`Contact role: ${r.error ?? 'failed'}`);
  }
  return result;
}

// MARK: Schema check

/** Mapping keys that name a field the app needs (the others are picklist values or relationship names). Same list as SFFieldCatalog.specs. */
export const SCHEMA_KEYS = [
  'member.firstName', 'member.lastName', 'member.email', 'member.phone', 'member.organization', 'member.title', 'member.leadSource',
  'member.birthDate', 'member.nationality', 'member.identificationType', 'member.passportNumber', 'member.passportExpiry',
  'member.passportIssuingCountry', 'member.greeting', 'member.dietary', 'member.emergencyContact', 'member.emergencyPhone',
  'programMember.attendanceStatus', 'programMember.status',
  'program.type', 'program.city', 'program.topic', 'program.topicDetails', 'program.driveFolder', 'program.agendaDocument', 'program.knowledgeBase',
  'program.feedbackForm', 'program.feedbackResponses', 'program.reportExternal', 'program.reportInternal', 'program.whatsappGroup',
  'program.letterSigner1', 'program.letterSigner2',
  'task.phase',
  'hostVisit.visitStart', 'hostVisit.visitEnd', 'hostVisit.listDeadline', 'hostVisit.location', 'hostVisit.recipient',
  'hostVisit.letterStatus', 'hostVisit.letterDocument', 'hostVisit.letterAddressee', 'hostVisit.letterAddresseeChecked', 'hostVisit.letterSigningId',
  'contact.greeting', 'contact.vip',
  'user.signatureRole', 'user.sponsoringOrganization',
];

export interface SchemaField { key: string; object: string; /** Object custom fields live on ("Activity" for Task). */ metadataObject: string; name: string; isCustom: boolean }

/** The fields of the current mapping, sorted by object and name. Entries mapped to "" are skipped. */
export function schemaFields(m: Mapping): SchemaField[] {
  const out: SchemaField[] = [];
  for (const key of SCHEMA_KEYS) {
    const object = GROUP_OBJECTS[key.split('.')[0]];
    const name = m.get(key);
    if (!object || !name) continue;
    out.push({ key, object, metadataObject: object === 'Task' ? 'Activity' : object, name, isCustom: name.endsWith('__c') });
  }
  return out.sort((a, b) => (a.object + '.' + a.name).localeCompare(b.object + '.' + b.name));
}

export interface SchemaReport {
  missing: { object: string; field: string; problem: 'notCreated' | 'noAccess'; custom: boolean }[];
  ok: number;
  total: number;
}

/**
 * Checks every field of the mapping against the org. Fields this user cannot see are looked up in the Tooling API
 * to tell "not created" from "created, but no field access". (Creating the fields is not ported: deploy the
 * metadata package with salesforce/deploy.sh, or use the desktop app's "Create missing fields".)
 */
export function schemaReport(sf: SalesforceClient): SchemaReport {
  const fields = schemaFields(sf.mapping);
  const names = new Map<string, Set<string>>();
  for (const object of new Set(fields.map((f) => f.object))) {
    let set: Set<string>;
    try { set = fieldNames(sf, object); } catch (e) { if (e instanceof HttpError) set = new Set(); else throw e; }
    names.set(object, set);
  }
  const absent = fields.filter((f) => !names.get(f.object)!.has(f.name));
  let existing = new Set<string>();
  const custom = absent.filter((f) => f.isCustom);
  if (custom.length) {
    try {
      const objects = [...new Set(custom.map((f) => f.metadataObject))].map((o) => `'${sf.esc(o)}'`).join(', ');
      const devNames = [...new Set(custom.map((f) => `'${sf.esc(f.name.slice(0, -3))}'`))].join(', ');
      existing = new Set(sf.toolingQuery(`SELECT DeveloperName, TableEnumOrId FROM CustomField WHERE TableEnumOrId IN (${objects}) AND DeveloperName IN (${devNames})`)
        .map((r) => `${str(r.TableEnumOrId)}.${str(r.DeveloperName)}__c`.toLowerCase()));
    } catch { /* the Tooling API may be closed to this user: report everything as not created */ }
  }
  return {
    missing: absent.map((f) => ({ object: f.object, field: f.name, custom: f.isCustom, problem: existing.has(`${f.metadataObject}.${f.name}`.toLowerCase()) ? 'noAccess' as const : 'notCreated' as const })),
    ok: fields.length - absent.length,
    total: fields.length,
  };
}
