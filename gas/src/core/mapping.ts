import defaults from '../../../config/salesforce-mapping.default.json';

/**
 * Maps what the app needs ("member.birthDate", "hostVisit.stageConfirmed" …) to the API names and picklist values of
 * a concrete Salesforce org. The defaults are the repository's `config/salesforce-mapping.default.json`, the single
 * contract shared with the desktop app. An org that is configured differently stores an override (same shape, only
 * the entries that differ) in the Script Property `mapping`.
 */

type Groups = Record<string, Record<string, unknown>>;

function flatten(groups: unknown): Record<string, string | string[]> {
  const out: Record<string, string | string[]> = {};
  if (typeof groups !== 'object' || groups === null) return out;
  for (const [g, v] of Object.entries(groups as Groups)) {
    if (g.startsWith('_') || typeof v !== 'object' || v === null) continue;
    for (const [k, val] of Object.entries(v)) {
      if (k.startsWith('_')) continue;
      if (typeof val === 'string' || (Array.isArray(val) && val.every((x) => typeof x === 'string'))) out[`${g}.${k}`] = val as string | string[];
    }
  }
  return out;
}

export const DEFAULT_MAPPING = flatten(defaults);

/** Object each mapping group belongs to (for the field check). */
export const GROUP_OBJECTS: Record<string, string> = {
  member: 'Lead', programMember: 'CampaignMember', program: 'Campaign', task: 'Task',
  hostVisit: 'Opportunity', contact: 'Contact', user: 'User',
};

export class Mapping {
  private values: Record<string, string | string[]>;

  /** `override`: same shape as the default file; unknown keys are ignored. */
  constructor(override?: unknown) {
    this.values = { ...DEFAULT_MAPPING };
    for (const [k, v] of Object.entries(flatten(override))) if (k in this.values) this.values[k] = v;
  }

  /** The value of one key, e.g. get('member.birthDate') → "Birth_Date__c". A list is joined with "|". */
  get(key: string): string {
    const v = this.values[key];
    if (v === undefined) throw new Error(`Unknown Salesforce mapping key ${key}`);
    return Array.isArray(v) ? v.join('|') : v;
  }

  list(key: string): string[] {
    const v = this.values[key];
    if (v === undefined) return [];
    return Array.isArray(v) ? v : [v];
  }

  /** Lead API name of a participant field. */
  memberField(f: string): string { return this.get(`member.${f}`); }

  /** Custom fields the app relies on, as {object, field}, sorted. */
  customFields(): { object: string; field: string }[] {
    const out: { object: string; field: string }[] = [];
    for (const [key, v] of Object.entries(this.values)) {
      const group = key.split('.')[0];
      const object = GROUP_OBJECTS[group];
      if (typeof v === 'string' && v.endsWith('__c') && object) out.push({ object, field: v });
    }
    return out.sort((a, b) => (a.object + a.field).localeCompare(b.object + b.field));
  }
}
