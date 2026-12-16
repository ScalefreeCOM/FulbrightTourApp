import { AppError, HttpError } from '../platform';
import type { ProgramRecord } from '../core/types';
import type { SalesforceClient } from './salesforce';

/** Program (Campaign) basics shared by several modules. The setup module adds creating and copying programs. */

/** Keys of the URL fields on the program, as in the mapping group "program". */
export type ProgramLinkKey = 'driveFolder' | 'agendaDocument' | 'knowledgeBase' | 'feedbackForm' | 'feedbackResponses' | 'reportExternal' | 'reportInternal';

const LINK_KEYS: ProgramLinkKey[] = ['driveFolder', 'agendaDocument', 'knowledgeBase', 'feedbackForm', 'feedbackResponses', 'reportExternal', 'reportInternal'];

const str = (v: unknown): string => (typeof v === 'string' ? v : '');

/** Field names of an object (describe), cached per request. */
const describeCache = new WeakMap<SalesforceClient, Map<string, Set<string>>>();
export function fieldNames(sf: SalesforceClient, object: string): Set<string> {
  let m = describeCache.get(sf);
  if (!m) describeCache.set(sf, (m = new Map()));
  let s = m.get(object);
  if (!s) {
    const d = sf.call('GET', `/sobjects/${object}/describe`) as { fields: { name: string }[] };
    s = new Set(d.fields.map((f) => f.name));
    m.set(object, s);
  }
  return s;
}

export function loadProgram(sf: SalesforceClient, id: string): ProgramRecord {
  const m = sf.mapping;
  const available = fieldNames(sf, 'Campaign');
  const optional: [keyof ProgramRecord, string][] = [
    ['city', m.get('program.city')], ['topic', m.get('program.topic')], ['topicDetails', m.get('program.topicDetails')], ['driveFolder', m.get('program.driveFolder')],
    ['agendaDocument', m.get('program.agendaDocument')], ['knowledgeBase', m.get('program.knowledgeBase')],
    ['feedbackForm', m.get('program.feedbackForm')], ['feedbackResponses', m.get('program.feedbackResponses')],
    ['reportExternal', m.get('program.reportExternal')], ['reportInternal', m.get('program.reportInternal')],
    ['letterSigner1', m.get('program.letterSigner1')], ['letterSigner2', m.get('program.letterSigner2')],
  ];
  const wanted = optional.filter(([, f]) => available.has(f));
  const rows = sf.query(`SELECT ${['Id', 'Name', 'StartDate', 'EndDate', ...wanted.map(([, f]) => f)].join(', ')} FROM Campaign WHERE Id = '${sf.esc(id)}' LIMIT 1`);
  const r = rows[0];
  if (!r) throw new AppError('The program was not found in the database (it may have been deleted).');
  const out: Record<string, string> = { id, name: str(r.Name), start: str(r.StartDate), end: str(r.EndDate), city: '', topic: '' };
  for (const [key, f] of wanted) out[key as string] = str(r[f]);
  return out as unknown as ProgramRecord;
}

/** Writes a link (empty/undefined clears it) into one URL field of the program. */
export function setProgramLink(sf: SalesforceClient, programId: string, key: ProgramLinkKey, url: string | undefined): void {
  if (!LINK_KEYS.includes(key)) throw new AppError('Unknown program link.');
  const field = sf.mapping.get(`program.${key}`);
  if (!fieldNames(sf, 'Campaign').has(field)) {
    throw new AppError(`The field ${field} is not deployed on Program yet. Deploy the Salesforce metadata package first (salesforce/deploy.sh in the repository).`);
  }
  try { sf.call('PATCH', `/sobjects/Campaign/${programId}`, { [field]: url ? url : null }); }
  catch (e) { if (e instanceof HttpError) throw new AppError(e.detail); throw e; }
}
