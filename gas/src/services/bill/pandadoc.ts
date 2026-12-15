import { AppError, HttpError, readableError } from '../../platform';
import type { Platform } from '../../platform';
import { PROP } from '../../core/config';
import type { ActionPlan, Json, ToolLink } from '../../core/bill/types';
import { approvalTitle } from '../../core/bill/persona';
import { SFIds } from '../../core/bill/recordIds';
import { PANDADOC_NOTES, PANDADOC_OPPORTUNITY_KEY, specsFor } from '../../core/bill/toolSpecs';
import type { SalesforceClient } from '../salesforce';
import { SalesforceScope } from './salesforce';
import type { AssistantTool, Integration } from './tools';

/**
 * Bill's PandaDoc tools: look up documents (open) and send a draft for signature (a change: read-only switch, approval,
 * and only documents of the selected program's host visits). The key is the shared Script Property `secret.pandadocKey`.
 * Mirrors Logic/PandaDocIntegration.swift and Services/PandaDocClient.swift.
 */

const BASE = 'https://api.pandadoc.com/public/v1';

export class PandaDocApi {
  constructor(private p: Platform) {}
  private get key(): string { return this.p.scriptProps.get(PROP.pandadocKey) ?? ''; }
  get isConfigured(): boolean { return this.key !== ''; }

  private call(method: 'get' | 'post', path: string, body?: Json): Json {
    if (!this.key) throw new AppError('No PandaDoc API key is set up for the team (Settings → PandaDoc).');
    const r = this.p.http({
      url: BASE + path, method, headers: { Authorization: `API-Key ${this.key}`, Accept: 'application/json' },
      ...(body !== undefined ? { contentType: 'application/json', body: JSON.stringify(body) } : {}),
    });
    if (r.status >= 400) throw new HttpError('PandaDoc', r.status, readableError(r.body));
    return r.body ? JSON.parse(r.body) : {};
  }

  /** Documents, newest first. `query` searches names; `opportunityId` filters on the host visit in the metadata. */
  listDocuments(query?: string, opportunityId?: string, count = 50): Json {
    const q = [`count=${count}`, 'order_by=-date_modified'];
    if (query) q.push(`q=${encodeURIComponent(query)}`);
    if (opportunityId) q.push(`metadata_${PANDADOC_OPPORTUNITY_KEY}=${encodeURIComponent(opportunityId)}`);
    return this.call('get', '/documents?' + q.join('&'));
  }
  details(id: string): Json { return this.call('get', `/documents/${id}/details`); }
  send(id: string, subject: string, message: string): void { this.call('post', `/documents/${id}/send`, { subject, message, silent: false }); }
}

export const isValidDocumentId = (s: string): boolean => /^[A-Za-z0-9]{10,40}$/.test(s);
export const documentUrl = (id: string): string => `https://app.pandadoc.com/a/#/documents/${id}`;
const link = (id: string, name: string): ToolLink => ({ title: name, url: documentUrl(id) });
const personName = (r: Json): string => [r.first_name, r.last_name].filter((x) => typeof x === 'string' && x).join(' ');

/** `sf` may be null (not connected): nothing can be sent then, because the program cannot be checked. */
export function createPandaDocIntegration(p: Platform, sf: SalesforceClient | null): Integration {
  const api = new PandaDocApi(p);
  const spec = (name: string) => specsFor('pandadoc').find((s) => s.name === name)!;

  const listTool: AssistantTool = {
    spec: spec('pandadoc_list_documents'),
    run(args) {
      const opp = typeof args.opportunityId === 'string' && args.opportunityId ? args.opportunityId : undefined;
      if (opp && !SFIds.isValid(opp)) throw new AppError('Invalid Opportunity id.');
      const r = api.listDocuments(typeof args.query === 'string' ? args.query : undefined, opp);
      const docs = ((r.results as Json[]) ?? []).map((d) => ({ id: d.id ?? null, name: d.name ?? null, status: d.status ?? null, created: d.date_created ?? null, modified: d.date_modified ?? null }));
      return {
        content: { documents: docs }, summary: `Listed PandaDoc documents — ${docs.length}`,
        links: docs.slice(0, 5).filter((d) => d.id).map((d) => link(String(d.id), String(d.name ?? d.id))),
      };
    },
  };

  const detailsTool: AssistantTool = {
    spec: spec('pandadoc_get_document'),
    run(args) {
      const id = String(args.id ?? '');
      if (!isValidDocumentId(id)) throw new AppError('Not a PandaDoc document id.');
      const d = api.details(id);
      const recipients = ((d.recipients as Json[]) ?? []).map((r) => ({ name: personName(r), email: r.email ?? null, role: r.role ?? null, signed: r.has_completed ?? null }));
      const name: string = d.name ?? id;
      return {
        content: { id, name, status: d.status ?? null, recipients, metadata: d.metadata ?? null, tags: d.tags ?? null, created: d.date_created ?? null, sent: d.date_sent ?? null, completed: d.date_completed ?? null },
        summary: `PandaDoc “${name}”: ${d.status ?? 'unknown'}`, links: [link(id, name)],
      };
    },
  };

  const sendTool: AssistantTool = {
    spec: spec('pandadoc_send'),
    plan(args): ActionPlan {
      const id = String(args.id ?? '');
      if (!isValidDocumentId(id)) throw new AppError('Not a PandaDoc document id.');
      const subject = String(args.subject ?? '').split(/\r?\n/).filter(Boolean).join(' ').trim();
      const message = String(args.message ?? '').trim();
      if (!subject || !message) throw new AppError('Give a subject and a message.');
      const d = api.details(id);
      const name: string = d.name ?? id;
      if (d.status !== 'document.draft') throw new AppError(`“${name}” is ${d.status ?? 'not ready'}, not a draft; only drafts can be sent.`);
      const recipients = ((d.recipients as Json[]) ?? []).map((r) => `${personName(r)} <${r.email ?? '?'}>`);
      if (!recipients.length) throw new AppError(`“${name}” has no recipients.`);
      return {
        title: approvalTitle(`send “${name}” for signature`),
        rows: [
          { object: 'PandaDoc', record: name, field: 'recipients', new: recipients.join(', ') },
          { object: 'PandaDoc', record: name, field: 'subject', new: subject.slice(0, 250) },
          { object: 'PandaDoc', record: name, field: 'message', new: message.slice(0, 2000) },
        ],
        warnings: ['PandaDoc emails the recipients at once; this cannot be undone.'],
        targets: [{ kind: 'existing', system: 'pandadoc', object: 'document', id }],
        payload: { id, name, subject: subject.slice(0, 250), message: message.slice(0, 2000) },
      };
    },
    run(_args, plan) {
      const pl = plan!.payload;
      api.send(pl.id, pl.subject, pl.message);
      return { content: { sent: true, id: pl.id }, summary: `Sent “${pl.name}” for signature`, links: [link(pl.id, pl.name)] };
    },
  };

  return {
    id: 'pandadoc', displayName: 'PandaDoc',
    get isConnected() { return api.isConfigured; },
    systemNotes: PANDADOC_NOTES,
    tools: [listTool, detailsTool, sendTool],
    /** A document is in scope when its host visit (metadata) is a visit of the selected program. */
    scopeViolations(targets, scope) {
      const reasons: string[] = [];
      for (const t of targets) {
        if (t.kind !== 'existing' || t.system !== 'pandadoc' || t.object !== 'document') { reasons.push(`${t.kind === 'existing' ? t.object : 'new ' + t.object}: Bill can only send existing PandaDoc documents`); continue; }
        const label = `document ${t.id}`;
        if (!sf) { reasons.push(`${label}: Salesforce is needed to check the program`); continue; }
        const opp = String(api.details(t.id).metadata?.[PANDADOC_OPPORTUNITY_KEY] ?? '');
        if (!SFIds.isValid(opp)) { reasons.push(`${label}: not linked to a host visit`); continue; }
        if (new SalesforceScope(sf, scope.programId).inScopeIds('Opportunity', [opp]).size === 0) reasons.push(`${label}: its host visit does not belong to the selected program`);
      }
      return reasons;
    },
  };
}
