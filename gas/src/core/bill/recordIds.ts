/**
 * Salesforce record ids in text the user reads. The app shows names, never ids: Bill's tool lines replace ids with
 * the records' names (`namingText` in services/bill/salesforce.ts); other messages replace them with a plain word.
 * Mirrors Logic/RecordIdText.swift.
 */

export const SFIds = {
  /** 15 or 18 letters/digits. Everything put into SOQL is checked against this. */
  isValid: (s: string): boolean => /^[A-Za-z0-9]{15}([A-Za-z0-9]{3})?$/.test(s),
  isValidName: (s: string): boolean => /^[A-Za-z0-9_]{1,80}$/.test(s),
  /** 15- and 18-character forms of the same id compare equal. */
  same: (a?: string | null, b?: string | null): boolean => !!a && !!b && a.length >= 15 && b.length >= 15 && a.slice(0, 15) === b.slice(0, 15),
  list: (ids: string[]): string => ids.map((i) => `'${i}'`).join(','),
  objectType(id: string): string | undefined {
    switch (id.slice(0, 3)) {
      case '701': return 'Campaign';
      case '006': return 'Opportunity';
      case '00Q': return 'Lead';
      case '003': return 'Contact';
      case '001': return 'Account';
      case '00T': return 'Task';
      case '00U': return 'Event';
      case '00v': return 'CampaignMember';
      case '00K': return 'OpportunityContactRole';
      case '005': return 'User';
      default: return undefined;
    }
  },
};

const PATTERN = /\b(701|006|00Q|003|001|00T|00U|00v|00K|005)[A-Za-z0-9]{12}(?:[A-Za-z0-9]{3})?\b/g;

/** Readable word per object, e.g. "member" for a Lead. */
export const OBJECT_WORDS: Record<string, string> = {
  Campaign: 'program', Opportunity: 'host visit', Lead: 'member', Contact: 'contact', Account: 'account', Task: 'activity',
  Event: 'event', CampaignMember: 'program member', OpportunityContactRole: 'contact role', User: 'user',
};

/** The ids in `text`, in order, without repeats. */
export function idsIn(text: string): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const m of text.matchAll(PATTERN)) {
    const id = m[0];
    if (/\d/.test(id) && !seen.has(id)) { seen.add(id); out.push(id); }
  }
  return out;
}

/** Replaces each id with `name(id)`, or else with "a member", "a program", ... */
export function replacingIds(text: string, name: (id: string) => string | undefined = () => undefined): string {
  let out = text;
  for (const id of idsIn(text)) {
    const type = SFIds.objectType(id);
    const label = (type && OBJECT_WORDS[type]) || 'record';
    const article = 'aeiou'.includes(label[0]) ? 'an' : 'a';
    out = out.split(id).join(name(id) ?? `${article} ${label}`);
  }
  return out;
}

/** For messages without a lookup: ids become "a member", "a program", ... */
export const scrubIds = (text: string): string => replacingIds(text);
