import { AppError, HttpError } from '../../platform';
import { DEFAULT_SCRUB } from '../../core/types';
import type { Mapping } from '../../core/mapping';
import { SalesforceClient } from '../salesforce';
import type { ActionPlan, ChangeRow, Json, RecordTarget, ToolLink, ToolOutput } from '../../core/bill/types';
import { targetLabel } from '../../core/bill/types';
import { SFIds, idsIn, replacingIds, scrubIds } from '../../core/bill/recordIds';
import { AUDIT_SUBJECT_PREFIX, isAuditSubject } from '../../core/bill/audit';
import { approvalTitle } from '../../core/bill/persona';
import { SF_DEFAULT_LIMIT, SF_MAX_RECORDS_PER_CHANGE, salesforceNotes, specsFor } from '../../core/bill/toolSpecs';
import type { AssistantTool, Integration } from './tools';

/**
 * Bill's Salesforce tools: open read access (describe, any SOQL) and approved changes (create, update) limited to the
 * selected program. Passport and emergency-contact data is blocked in every direction. There is no delete tool.
 * Mirrors Logic/SalesforceIntegration.swift (not ported: lead conversion, which needs the SOAP API, and copying host
 * visits between programs; both stay in the desktop app).
 */

// MARK: Guard for personal data

/** Lowercased API names of the blocked fields (the data deleted after the tour), from the org's field mapping. */
export function blockedFields(mapping: Mapping): Set<string> {
  return new Set(DEFAULT_SCRUB.map((f) => mapping.memberField(f).toLowerCase()).filter((x) => x !== ''));
}

/** Why a SOQL query may not run, or null. Any mention of a blocked field (also through relationships, filters or aggregates) and FIELDS(ALL/CUSTOM) are refused. */
export function soqlRefusal(soql: string, blocked: Set<string>): string | null {
  const lower = soql.toLowerCase();
  if (/fields\s*\(\s*(all|custom)\s*\)/.test(lower)) {
    return 'FIELDS(ALL) and FIELDS(CUSTOM) are not allowed, because they would include passport data. Name the fields you need.';
  }
  const tokens = new Set(lower.split(/[^a-z0-9_]+/).filter(Boolean));
  const hits = [...tokens].filter((t) => blocked.has(t)).sort();
  return hits.length ? `The query mentions passport or emergency-contact fields (${hits.join(', ')}), which Bill may not access.` : null;
}

export const blockedIn = (fields: string[], blocked: Set<string>): string[] => fields.filter((f) => blocked.has(f.toLowerCase())).sort();

/** Removes blocked fields from a result, at any depth. */
export function stripBlocked(v: Json, blocked: Set<string>): Json {
  if (Array.isArray(v)) return v.map((x) => stripBlocked(x, blocked));
  if (v && typeof v === 'object') {
    return Object.fromEntries(Object.entries(v).filter(([k]) => !blocked.has(k.toLowerCase())).map(([k, x]) => [k, stripBlocked(x, blocked)]));
  }
  return v;
}

// MARK: Helpers

/** Adds `LIMIT 200` to queries without a final LIMIT (not to COUNT() queries). */
export function withLimit(soql: string): string {
  let s = soql.trim();
  while (s.endsWith(';')) s = s.slice(0, -1).trim();
  const lower = s.toLowerCase();
  if (/\blimit\s+\d+(\s+offset\s+\d+)?\s*$/.test(lower)) return s;
  if (/^select\s+count\(\s*\)/.test(lower)) return s;
  return `${s} LIMIT ${SF_DEFAULT_LIMIT}`;
}

/** The object after the first FROM. */
export const fromObject = (soql: string): string | undefined => soql.match(/\bfrom\s+([A-Za-z0-9_]+)/i)?.[1];

/** Drops Salesforce's `attributes` noise. */
export function cleanRecord(v: Json): Json {
  if (Array.isArray(v)) return v.map(cleanRecord);
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).filter(([k]) => k !== 'attributes').map(([k, x]) => [k, cleanRecord(x)]));
  return v;
}

const display = (v: Json): string | undefined => (v === null || v === undefined ? undefined : typeof v === 'string' ? v : typeof v === 'boolean' ? String(v) : JSON.stringify(v));

/** Objects whose ids are replaced by names, and how their name is read. */
const NAMED_OBJECTS: Record<string, string[]> = {
  Lead: ['FirstName', 'LastName'], Contact: ['FirstName', 'LastName'], Account: ['Name'], Campaign: ['Name'], Opportunity: ['Name'], User: ['Name'],
  Task: ['Subject'], Event: ['Subject'],
};
const PLAN_NAMED = ['Lead', 'Contact', 'Account', 'Campaign', 'Opportunity', 'User'];
const OBJECT_LABELS: Record<string, string> = { CampaignMember: 'Program member', OpportunityContactRole: 'Contact role', Opportunity: 'Host visit', Campaign: 'Program', Lead: 'Member' };

/** Fields Salesforce requires on create (not nillable, no default). */
export function requiredFields(d: Json): { name: string; label: string }[] {
  return ((d.fields as Json[]) ?? []).filter((f) => f.createable === true && f.nillable === false && f.defaultedOnCreate !== true && f.type !== 'boolean' && typeof f.name === 'string')
    .map((f) => ({ name: f.name as string, label: (f.label as string) ?? f.name }));
}

export function checkRequired(records: Record<string, Json>[], object: string, d: Json): void {
  const missing: string[] = [];
  for (const { name, label } of requiredFields(d)) {
    const lacking = records.filter((r) => {
      const k = Object.keys(r).find((x) => x.toLowerCase() === name.toLowerCase());
      const v = k === undefined ? undefined : r[k];
      return v === undefined || v === null || (typeof v === 'string' && v.trim() === '');
    });
    if (lacking.length) missing.push(`${name} (${label})${records.length > 1 ? ` in ${lacking.length} of ${records.length} records` : ''}`);
  }
  if (missing.length) throw new AppError(`Required ${object} fields are missing: ${missing.join(', ')}. Fill them, then try again.`);
}

/** Fields must exist, be settable, and not be blocked. */
export function checkFields(fields: string[], object: string, d: Json, flag: 'createable' | 'updateable', blocked: Set<string>): void {
  const b = blockedIn(fields, blocked);
  if (b.length) throw new AppError(`Passport and emergency-contact fields cannot be written by Bill: ${b.join(', ')}.`);
  const known = new Map<string, Json>(((d.fields as Json[]) ?? []).map((f) => [String(f.name).toLowerCase(), f]));
  const unknown = [...new Set(fields.filter((f) => !known.has(f.toLowerCase())))].sort();
  if (unknown.length) throw new AppError(`${object} has no field(s) ${unknown.join(', ')}. Use salesforce_describe.`);
  const readOnly = [...new Set(fields.filter((f) => known.get(f.toLowerCase())?.[flag] !== true))].sort();
  if (readOnly.length) throw new AppError(`These ${object} fields cannot be set: ${readOnly.join(', ')}.`);
}

export const nameFieldOf = (d: Json): string | undefined => ((d.fields as Json[]) ?? []).find((f) => f.nameField === true)?.name;

interface WriteResult { id?: string | null; success: boolean; error?: string }

function writeOutput(results: WriteResult[], verb: string, object: string, sf: SalesforceClient): ToolOutput {
  const ok = results.filter((r) => r.success && r.id);
  const failed = results.map((r, i) => ({ r, i })).filter(({ r }) => !r.success).map(({ r, i }) => ({ index: i, id: r.id ?? null, error: r.error || 'failed' }));
  let summary = `${verb} ${ok.length} ${object} record${ok.length === 1 ? '' : 's'}`;
  if (failed.length) {
    summary += `, ${failed.length} failed`;
    const why = failed[0].error;
    if (why !== 'failed') summary += ` (${why.length > 160 ? why.slice(0, 159) + '…' : why})`;
  }
  return {
    content: { succeeded: ok.map((r) => r.id), failed },
    summary,
    links: ok.slice(0, 10).map((r) => ({ title: `${object} ${r.id}`, url: sf.recordURL(r.id as string) })),
  };
}

// MARK: Scope rules

export const LINK_FIELDS: Record<string, string[]> = {
  Opportunity: ['CampaignId'], CampaignMember: ['CampaignId'], Campaign: ['ParentId'], OpportunityContactRole: ['OpportunityId'],
  Task: ['WhatId', 'WhoId'], Event: ['WhatId', 'WhoId'],
};

/** Which records belong to the selected program. Fails closed: anything that can't be shown to belong to the program is out of scope. */
export class SalesforceScope {
  constructor(private sf: SalesforceClient, private programId: string) {}

  violations(targets: RecordTarget[]): string[] {
    if (!SFIds.isValid(this.programId)) return targets.map((t) => `${targetLabel(t)}: the selected program has no valid id`);
    const out: string[] = [];
    const existing = new Map<string, string[]>();
    for (const t of targets) {
      if (t.kind === 'existing') {
        if (!SFIds.isValid(t.id)) { out.push(`${t.object} ${t.id}: invalid id`); continue; }
        existing.set(t.object, [...(existing.get(t.object) ?? []), t.id]);
      } else {
        const reason = this.newRecordViolation(t.object, t.fields);
        if (reason) out.push(reason);
      }
    }
    for (const object of [...existing.keys()].sort()) {
      const ids = existing.get(object)!;
      const inScope = this.inScopeIds(object, ids);
      for (const id of ids) if (!inScope.has(id.slice(0, 15))) out.push(`${object} ${id} does not belong to the selected program`);
    }
    return out;
  }

  private rows(soql: string): Json[] { return this.sf.query(soql); }
  private ids15(rs: Json[], field: string): Set<string> {
    return new Set(rs.map((r) => r[field]).filter((x): x is string => typeof x === 'string').map((x) => x.slice(0, 15)));
  }

  /** Ids (15-char) among `ids` that belong to the program. */
  inScopeIds(object: string, ids: string[]): Set<string> {
    if (!ids.length || !ids.every(SFIds.isValid)) return new Set();
    const list = SFIds.list(ids);
    const p = this.programId;
    switch (object) {
      case 'Campaign':
        return this.ids15(this.rows(`SELECT Id, ParentId FROM Campaign WHERE Id IN (${list})`).filter((r) => SFIds.same(r.Id, p) || SFIds.same(r.ParentId, p)), 'Id');
      case 'Opportunity':
        return this.ids15(this.rows(`SELECT Id FROM Opportunity WHERE Id IN (${list}) AND CampaignId = '${p}'`), 'Id');
      case 'OpportunityContactRole':
        return this.ids15(this.rows(`SELECT Id FROM OpportunityContactRole WHERE Id IN (${list}) AND Opportunity.CampaignId = '${p}'`), 'Id');
      case 'CampaignMember':
        return this.ids15(this.rows(`SELECT Id FROM CampaignMember WHERE Id IN (${list}) AND CampaignId = '${p}'`), 'Id');
      case 'Lead':
        return this.ids15(this.rows(`SELECT LeadId FROM CampaignMember WHERE CampaignId = '${p}' AND LeadId IN (${list})`), 'LeadId');
      case 'Contact': {
        const members = this.ids15(this.rows(`SELECT ContactId FROM CampaignMember WHERE CampaignId = '${p}' AND ContactId IN (${list})`), 'ContactId');
        const roles = this.ids15(this.rows(`SELECT ContactId FROM OpportunityContactRole WHERE Opportunity.CampaignId = '${p}' AND ContactId IN (${list})`), 'ContactId');
        return new Set([...members, ...roles]);
      }
      case 'Task': case 'Event': {
        const ok = new Set<string>();
        for (const r of this.rows(`SELECT Id, WhatId, WhoId, Subject FROM ${object} WHERE Id IN (${list})`)) {
          if (typeof r.Id !== 'string') continue;
          // the audit trail of Bill's chats is never changed or deleted by Bill
          if (isAuditSubject(r.Subject)) continue;
          if (this.linkInScope(r.WhatId) || this.linkInScope(r.WhoId)) ok.add(r.Id.slice(0, 15));
        }
        return ok;
      }
      default:
        return new Set(); // existing Accounts and every other object: read-only
    }
  }

  /** Whether a referenced record (by id) belongs to the program. */
  linkInScope(id: unknown): boolean {
    if (typeof id !== 'string' || !SFIds.isValid(id)) return false;
    const type = SFIds.objectType(id);
    if (!type || !['Campaign', 'Opportunity', 'Lead', 'Contact'].includes(type)) return false;
    return this.inScopeIds(type, [id]).size > 0;
  }

  newRecordViolation(object: string, fields: Record<string, Json>): string | null {
    const id = (k: string): string | undefined => (typeof fields[k] === 'string' ? (fields[k] as string) : undefined);
    const p = this.programId;
    let ok: boolean;
    switch (object) {
      case 'Opportunity': case 'CampaignMember': ok = SFIds.same(id('CampaignId'), p); break; // a CampaignMember may name any existing Lead or Contact
      case 'Campaign': ok = SFIds.same(id('ParentId'), p); break;
      case 'OpportunityContactRole': { const opp = id('OpportunityId'); ok = SFIds.objectType(opp ?? '') === 'Opportunity' && this.linkInScope(opp); break; }
      case 'Lead': case 'Contact': case 'Account': ok = true; break; // new people and host organisations regardless of the program; joining the program is a separate, checked record
      case 'Task': case 'Event': {
        const what = id('WhatId'), who = id('WhoId');
        ok = (what !== undefined || who !== undefined) && (what === undefined || this.linkInScope(what)) && (who === undefined || this.linkInScope(who)) && !isAuditSubject(id('Subject'));
        break;
      }
      default: ok = false;
    }
    if (ok) return null;
    switch (object) {
      case 'Opportunity': case 'CampaignMember': return `new ${object} must have CampaignId = the selected program`;
      case 'Campaign': return 'a new Campaign must be a child of the selected program (ParentId)';
      case 'OpportunityContactRole': return 'new OpportunityContactRole must belong to a host visit of the selected program';
      case 'Task': case 'Event': return `new ${object} must be linked (WhatId/WhoId) to records of the selected program, and its subject may not start with "${AUDIT_SUBJECT_PREFIX}" (reserved for the audit trail)`;
      default: return `${object} records are read-only for Bill`;
    }
  }
}

// MARK: Integration

export function createSalesforceIntegration(sf: SalesforceClient): Integration {
  const mapping = sf.mapping;
  const blocked = blockedFields(mapping);
  const describeCache = new Map<string, Json>();
  const describe = (object: string): Json => {
    const k = object.toLowerCase();
    let d = describeCache.get(k);
    if (!d) { d = sf.call('GET', `/sobjects/${object}/describe`); describeCache.set(k, d); }
    return d!;
  };
  const objectName = (args: Json): string => {
    if (typeof args.object !== 'string' || !SFIds.isValidName(args.object)) throw new AppError('Invalid or missing object name.');
    return args.object;
  };

  /** 15-char id -> name, one query per object type; ids that can't be read are left out. */
  const recordNames = (ids: string[]): Map<string, string> => {
    const names = new Map<string, string>();
    const byType = new Map<string, string[]>();
    for (const id of new Set(ids.filter(SFIds.isValid))) {
      const t = SFIds.objectType(id);
      if (t && NAMED_OBJECTS[t]) byType.set(t, [...(byType.get(t) ?? []), id]);
    }
    for (const [type, group] of byType) {
      const fields = NAMED_OBJECTS[type];
      try {
        for (const r of sf.query(`SELECT Id, ${fields.join(', ')} FROM ${type} WHERE Id IN (${SFIds.list(group)})`)) {
          const name = fields.map((f) => (typeof r[f] === 'string' ? (r[f] as string).trim() : '')).filter(Boolean).join(' ');
          if (typeof r.Id === 'string' && name) names.set(r.Id.slice(0, 15), name);
        }
      } catch { /* best effort */ }
    }
    return names;
  };

  /** `text` with every record id replaced by the record's name, or by "a member", "a program", ... */
  const namingText = (text: string): string => {
    const ids = idsIn(text);
    if (!ids.length) return text;
    const names = recordNames(ids);
    return replacingIds(text, (id) => { const n = names.get(id.slice(0, 15)); return n ? `“${n}”` : undefined; });
  };

  const namingLinks = (links: ToolLink[]): ToolLink[] => {
    const idOf = (l: ToolLink): string | undefined => {
      const last = l.url.split('/').pop() ?? '';
      return SFIds.isValid(last) && (l.title.includes(last) || l.title.includes(last.slice(0, 15))) ? last : undefined;
    };
    const ids = links.map(idOf).filter((x): x is string => !!x);
    if (!ids.length) return links.map((l) => ({ title: scrubIds(l.title), url: l.url }));
    const names = recordNames(ids);
    return links.map((l) => {
      const id = idOf(l);
      if (!id) return { title: scrubIds(l.title), url: l.url };
      const n = names.get(id.slice(0, 15));
      if (n) return { title: n, url: l.url };
      const type = SFIds.objectType(id);
      return { title: type ? OBJECT_LABELS[type] ?? type : 'Record', url: l.url };
    });
  };

  /** The approval card shows names instead of record ids; the payload keeps them. */
  const namingIds = (plan: ActionPlan): ActionPlan => {
    const isId = (s?: string): string | undefined => {
      if (!s || !SFIds.isValid(s)) return undefined;
      const t = SFIds.objectType(s);
      return t && PLAN_NAMED.includes(t) ? s : undefined;
    };
    const ids = new Set<string>();
    for (const r of plan.rows) for (const x of [r.record, r.old, r.new]) { const i = isId(x); if (i) ids.add(i); }
    if (!ids.size) return plan;
    const names = recordNames([...ids]);
    const named = (s?: string): string | undefined => { const i = isId(s); return i ? names.get(i.slice(0, 15)) ?? s : s; };
    return { ...plan, rows: plan.rows.map((r): ChangeRow => ({ ...r, record: named(r.record) ?? r.record, old: named(r.old), new: named(r.new) })) };
  };

  const nameError = (e: unknown): unknown => (e instanceof AppError || e instanceof HttpError ? new AppError(namingText(e.message)) : e);

  const wrap = (tool: AssistantTool): AssistantTool => ({
    spec: tool.spec,
    plan: tool.plan && ((args, tc) => {
      try {
        const p = namingIds(tool.plan!(args, tc));
        return { ...p, warnings: p.warnings.map(namingText) };
      } catch (e) { throw nameError(e); }
    }),
    run: (args, plan, tc) => {
      try {
        const out = tool.run(args, plan, tc);
        return { ...out, summary: namingText(out.summary), links: namingLinks(out.links ?? []) };
      } catch (e) { throw nameError(e); }
    },
  });

  const spec = (name: string) => specsFor('salesforce').find((s) => s.name === name)!;

  const describeTool: AssistantTool = {
    spec: spec('salesforce_describe'),
    run(args) {
      const object = typeof args.object === 'string' ? args.object.trim() : '';
      if (object) {
        if (!SFIds.isValidName(object)) throw new AppError(`Invalid object name ${object}.`);
        const d = describe(object);
        const fields = ((d.fields as Json[]) ?? []).filter((f) => !blocked.has(String(f.name).toLowerCase())).map((f) => {
          const o: Json = { name: f.name, label: f.label ?? null, type: f.type ?? null };
          if (f.createable === true) o.createable = true;
          if (f.updateable === true) o.updateable = true;
          if (f.nillable === false && f.createable === true && f.defaultedOnCreate !== true) o.required = true;
          if (Array.isArray(f.referenceTo) && f.referenceTo.length) o.referenceTo = f.referenceTo;
          if (typeof f.relationshipName === 'string') o.relationshipName = f.relationshipName;
          const values = ((f.picklistValues as Json[]) ?? []).filter((v) => v.active !== false).map((v) => v.value);
          if (values.length) o.picklistValues = values;
          return o;
        });
        return { content: { object, label: d.label ?? null, fields }, summary: `Described ${object} — ${fields.length} fields` };
      }
      const g = sf.call('GET', '/sobjects') as Json;
      const objects = ((g.sobjects as Json[]) ?? []).filter((o) => o.queryable === true && typeof o.name === 'string' && !/(History|Share|Feed|ChangeEvent)$/.test(o.name))
        .map((o) => ({ name: o.name, label: o.label ?? null }));
      return { content: { objects }, summary: `Listed ${objects.length} objects` };
    },
  };

  const queryTool: AssistantTool = {
    spec: spec('salesforce_query'),
    run(args) {
      const soql = withLimit(typeof args.soql === 'string' ? args.soql : '');
      if (!soql.toLowerCase().startsWith('select')) throw new AppError('Only SELECT queries can be run.');
      const refusal = soqlRefusal(soql, blocked);
      if (refusal) throw new AppError(refusal);
      const page = sf.call('GET', `/query?q=${encodeURIComponent(soql)}`) as Json;
      const records = ((page.records as Json[]) ?? []).map((r) => cleanRecord(stripBlocked(r, blocked)));
      const object = fromObject(soql) ?? 'records';
      const total = typeof page.totalSize === 'number' ? page.totalSize : records.length;
      const content: Json = { totalSize: total, records };
      if (page.done === false || total > records.length) content.more = 'Not all rows were returned; narrow the query or use LIMIT/OFFSET.';
      const links: ToolLink[] = records.slice(0, 10).flatMap((r) => {
        if (typeof r.Id !== 'string') return [];
        const person = [r.FirstName, r.LastName].filter((x) => typeof x === 'string' && x).join(' ');
        return [{ title: (r.Name as string) || (r.Subject as string) || person || r.Id, url: sf.recordURL(r.Id) }];
      });
      const isCount = records.length === 0 && soql.toLowerCase().includes('count()');
      return {
        content,
        summary: isCount ? `Counted ${object} — ${total}` : `Queried ${object} — ${records.length} record${records.length === 1 ? '' : 's'}`,
        links,
      };
    },
  };

  /** One warning per new Account whose name already exists, so the user can decline a duplicate. */
  const sameNameWarnings = (records: Record<string, Json>[]): string[] => {
    const names = [...new Set(records.map((r) => (typeof r.Name === 'string' ? r.Name.trim() : '')).filter(Boolean))].sort();
    const found = new Set<string>();
    for (let i = 0; i < names.length; i += 50) {
      const list = names.slice(i, i + 50).map((n) => `'${SalesforceClient.esc(n)}'`).join(',');
      for (const r of sf.query(`SELECT Name FROM Account WHERE Name IN (${list})`)) if (typeof r.Name === 'string') found.add(r.Name);
    }
    return [...found].sort().map((n) => `An Account named “${n}” already exists.`);
  };

  const createTool: AssistantTool = {
    spec: spec('salesforce_create'),
    plan(args) {
      const object = objectName(args);
      const records = ((args.records as unknown[]) ?? []).filter((r): r is Record<string, Json> => !!r && typeof r === 'object' && !Array.isArray(r));
      if (!records.length) throw new AppError('No records given.');
      if (records.length > SF_MAX_RECORDS_PER_CHANGE) throw new AppError(`At most ${SF_MAX_RECORDS_PER_CHANGE} records per change.`);
      const d = describe(object);
      checkFields(records.flatMap((r) => Object.keys(r)), object, d, 'createable', blocked);
      checkRequired(records, object, d);
      const nameField = nameFieldOf(d);
      const rows: ChangeRow[] = [];
      records.forEach((r, i) => {
        const label = (nameField && typeof r[nameField] === 'string' ? (r[nameField] as string) : '') || `new record ${i + 1}`;
        for (const k of Object.keys(r).sort()) rows.push({ object, record: label, field: k, new: display(r[k]) });
      });
      const n = records.length;
      return {
        title: approvalTitle(`create ${n} ${object} record${n === 1 ? '' : 's'}`), rows, warnings: object === 'Account' ? sameNameWarnings(records) : [],
        targets: records.map((r) => ({ kind: 'new' as const, system: 'salesforce', object, fields: r })),
        payload: { object, records },
      };
    },
    run(_args, plan) {
      const object: string = plan!.payload.object;
      const res = sf.createMany(object, plan!.payload.records as Json[]);
      return writeOutput(res.map((r) => ({ id: r.id, success: r.id !== null, error: r.error })), 'Created', object, sf);
    },
  };

  const updateTool: AssistantTool = {
    spec: spec('salesforce_update'),
    plan(args) {
      const object = objectName(args);
      const updates: { id: string; fields: Record<string, Json> }[] = [];
      for (const u of (args.updates as Json[]) ?? []) {
        if (typeof u?.id !== 'string' || !u.fields || typeof u.fields !== 'object' || Array.isArray(u.fields)) continue;
        const fields = Object.fromEntries(Object.entries(u.fields).filter(([k]) => k.toLowerCase() !== 'id'));
        if (Object.keys(fields).length) updates.push({ id: u.id, fields });
      }
      if (!updates.length) throw new AppError('No updates given.');
      if (updates.length > SF_MAX_RECORDS_PER_CHANGE) throw new AppError(`At most ${SF_MAX_RECORDS_PER_CHANGE} records per change.`);
      const ids = updates.map((u) => u.id);
      if (!ids.every(SFIds.isValid)) throw new AppError('Invalid record id.');
      if (new Set(ids.map((i) => i.slice(0, 15))).size !== ids.length) throw new AppError('Each record may appear only once.');
      const d = describe(object);
      const fieldNames = [...new Set(updates.flatMap((u) => Object.keys(u.fields)))];
      checkFields(fieldNames, object, d, 'updateable', blocked);
      const nameField = nameFieldOf(d);
      const select = [...new Set(['Id', ...fieldNames, ...(nameField ? [nameField] : [])])].sort();
      const current = sf.call('GET', `/query?q=${encodeURIComponent(`SELECT ${select.join(', ')} FROM ${object} WHERE Id IN (${SFIds.list(ids)})`)}`) as Json;
      const byId = new Map<string, Json>(((current.records as Json[]) ?? []).map((r) => [String(r.Id).slice(0, 15), r]));
      const rows: ChangeRow[] = [];
      const targets: RecordTarget[] = [];
      for (const u of updates) {
        const rec = byId.get(u.id.slice(0, 15));
        if (!rec) throw new AppError(`${object} ${u.id} was not found.`);
        const label = (nameField && typeof rec[nameField] === 'string' ? (rec[nameField] as string) : '') || u.id;
        for (const k of Object.keys(u.fields).sort()) rows.push({ object, record: label, field: k, old: display(rec[k]), new: display(u.fields[k]) });
        targets.push({ kind: 'existing', system: 'salesforce', object, id: u.id });
        // Moving a record (e.g. a visit to another program): the destination must be in scope too.
        const links = Object.fromEntries(Object.entries(u.fields).filter(([k]) => (LINK_FIELDS[object] ?? []).includes(k)));
        if (Object.keys(links).length) targets.push({ kind: 'new', system: 'salesforce', object, fields: links });
      }
      const n = updates.length;
      return {
        title: approvalTitle(`update ${n} ${object} record${n === 1 ? '' : 's'}`), rows, warnings: [], targets,
        payload: { object, updates },
      };
    },
    run(_args, plan) {
      const object: string = plan!.payload.object;
      const res = sf.updateMany(object, (plan!.payload.updates as { id: string; fields: Json }[]).map((u) => ({ id: u.id, fields: u.fields })));
      return writeOutput(res.map((r) => ({ id: r.id, success: r.success, error: r.error })), 'Updated', object, sf);
    },
  };

  return {
    id: 'salesforce', displayName: 'Salesforce',
    get isConnected() { return sf.isConnected; },
    systemNotes: salesforceNotes(mapping),
    tools: [describeTool, queryTool, createTool, updateTool].map(wrap),
    scopeViolations(targets, scope) {
      return new SalesforceScope(sf, scope.programId).violations(targets).map(namingText);
    },
  };
}
