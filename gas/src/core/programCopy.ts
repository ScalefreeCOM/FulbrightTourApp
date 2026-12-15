import type { Mapping } from './mapping';
import { addDays, daysBetween, isDay } from './phasePlan';

/**
 * Rules for starting a new tour from an earlier one (e.g. Brussels next year): the program (Campaign) and its host
 * visits (Opportunities, with their contact roles) are copied; attendees, documents and results are not.
 * Port of Logic/ProgramCopy.swift. Days are "YYYY-MM-DD" strings. Pure functions; no runtime import of the mapping
 * so the page can use `suggestedName` too.
 */

type Fields = Record<string, any>;

/** Program fields that are never copied: documents of the old tour, its results, and what the user enters. */
export function excludedCampaignFields(m: Mapping): Set<string> {
  const s = new Set(['Id', 'Name', 'StartDate', 'EndDate', 'ParentId', 'ActualCost', 'NumberSent', 'Status', 'IsActive']);
  for (const k of ['driveFolder', 'agendaDocument', 'feedbackForm', 'feedbackResponses', 'reportExternal', 'reportInternal', 'whatsappGroup', 'knowledgeBase']) s.add(m.get(`program.${k}`));
  return s;
}

/**
 * Host-visit fields that are never copied: the stage starts over, times and deadlines are agreed anew, fields
 * Salesforce derives from the stage, and links to other records of last year's deal.
 */
export function excludedOpportunityFields(m: Mapping): Set<string> {
  const s = new Set(['Id', 'Name', 'CampaignId', 'StageName', 'CloseDate', 'Probability', 'ForecastCategoryName', 'ContactId', 'SyncedQuoteId', 'ContractId', 'Loss_Reason__c']);
  for (const k of ['visitStart', 'visitEnd', 'listDeadline']) s.add(m.get(`hostVisit.${k}`));
  return s;
}

/** Writable, non-null, non-object values of the source whose field is creatable and not excluded. */
function copyable(source: Fields, creatable: Set<string>, excluded: Set<string>): Fields {
  const f: Fields = {};
  for (const [k, v] of Object.entries(source)) {
    if (!creatable.has(k) || excluded.has(k) || v === null || v === undefined || (typeof v === 'object')) continue;
    f[k] = v;
  }
  return f;
}

/**
 * Fields for the new program: the old program's creatable fields minus the excluded ones, plus name, dates, the
 * parent of the old program and the global knowledge base.
 */
export function campaignFields(m: Mapping, o: { source: Fields; creatable: Set<string>; name: string; start: string; end: string; knowledgeBaseURL: string }): Fields {
  const f = copyable(o.source, o.creatable, excludedCampaignFields(m));
  f.Name = o.name.trim().slice(0, 80);
  f.StartDate = o.start;
  f.EndDate = o.end;
  f.IsActive = true;
  if (typeof o.source.ParentId === 'string' && o.source.ParentId !== '') f.ParentId = o.source.ParentId;
  const kb = m.get('program.knowledgeBase');
  if (o.creatable.has(kb) && o.knowledgeBaseURL) f[kb] = o.knowledgeBaseURL;
  return f;
}

/**
 * Fields for a copied host visit: same organization and contacts, stage back to "identified", close date moved by
 * the distance between the tours, last year's outcome noted in the description. `checkboxes`: checkbox fields of
 * the object; they start empty (e.g. "Budget Confirmed" is per tour).
 */
export function opportunityFields(m: Mapping, o: {
  source: Fields; creatable: Set<string>; checkboxes?: Set<string>; programId: string; oldProgramName: string; newProgramName: string;
  shiftDays: number; fallbackClose: string;
}): Fields {
  const excluded = new Set([...excludedOpportunityFields(m), ...(o.checkboxes ?? [])]);
  const f = copyable(o.source, o.creatable, excluded);
  const oldName = typeof o.source.Name === 'string' ? o.source.Name : '';
  f.Name = renamed(oldName, o.oldProgramName, o.newProgramName).slice(0, 120);
  f.CampaignId = o.programId;
  f.StageName = m.get('hostVisit.stageIdentified');
  const oldClose = typeof o.source.CloseDate === 'string' && isDay(o.source.CloseDate) ? o.source.CloseDate : undefined;
  f.CloseDate = oldClose ? addDays(oldClose, o.shiftDays) : o.fallbackClose;
  if (o.creatable.has('Description')) {
    const stage = typeof o.source.StageName === 'string' ? o.source.StageName : '';
    const note = `Copied from “${oldName}” (${o.oldProgramName}), stage there: ${stage}.`;
    const old = (typeof o.source.Description === 'string' ? o.source.Description : '').trim();
    f.Description = (old === '' ? note : `${note}\n\n${old}`).slice(0, 32000);
  }
  return f;
}

/** "2026.09" or "2026" at the start of a program name. */
export function datePrefix(s: string): string | undefined {
  for (const re of [/^\s*((?:19|20)\d{2}\.\d{2})\b/, /^\s*((?:19|20)\d{2})\b/]) {
    const m = s.match(re);
    if (m) return m[1];
  }
  return undefined;
}

/**
 * Replaces the old program's name in a record name ("2026.09 Brussels Study Tour – EU Commission" →
 * "2027.09 Brussels Study Tour – EU Commission"); otherwise replaces the leading "yyyy.MM" / year token.
 */
export function renamed(name: string, from: string, to: string): string {
  const o = from.trim(), n = to.trim();
  if (o === '' || n === '' || o === n) return name;
  if (name.includes(o)) return name.split(o).join(n);
  const op = datePrefix(o), np = datePrefix(n);
  if (op && np && name.includes(op)) return name.split(op).join(np);
  return name;
}

/**
 * Suggested name for next year's tour: "2026.09 Brussels Study Tour" → "2027.09 Brussels Study Tour" (date token from
 * the new start day); without a date token the years in the name are increased.
 */
export function suggestedName(old: string, newStart: string): string {
  const [y, mo] = newStart.split('-');
  const p = datePrefix(old);
  if (p && p.length === 7) return old.split(p).join(`${y}.${mo}`);
  if (!/^\d{4}$/.test(y ?? '')) return old;
  const re = /\b(?:19|20)\d{2}\b/g;
  if (!re.test(old)) return `${old} ${y}`;
  return old.replace(/\b(?:19|20)\d{2}\b/g, y);
}

/** Whole days between the two start days (used to move close dates). */
export function shiftDays(oldStart: string, newStart: string): number { return daysBetween(oldStart, newStart); }

/** What will be copied (shown before the user confirms). */
export interface CopyPreview { visits: number; declined: number; contactRoles: number; files: number; memberStatuses: string[] }

export interface CopyResult { programId: string; visits: number; contactRoles: number; statuses: number; failed: string[] }
