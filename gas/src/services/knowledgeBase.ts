import { HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { extractJson } from './ai';
import { redact } from '../core/inboxTriage';

/**
 * The knowledge base: confirmed facts the email assistant may use. It lives in a Google Doc referenced by the program's
 * knowledge base field (default: the team's shared document from the configuration). Port of KnowledgeBase.swift;
 * Docs REST v1 with the user's token (scope documents).
 */

type Json = Record<string, any>;

/** The document id in a Google Docs URL (…/document/d/<id>/edit?tab=…); a bare id is accepted too. */
export function documentId(urlOrId: string): string | null {
  const t = urlOrId.trim();
  const m = t.match(/\/document\/d\/([A-Za-z0-9_-]{10,})/);
  if (m) return m[1];
  return /^[A-Za-z0-9_-]{20,}$/.test(t) ? t : null;
}

/** Plain text of a Docs API `documents.get` answer (all tabs, paragraphs and tables). */
export function textFromDocument(doc: Json): string {
  let out = '';
  const walk = (content: Json[]): void => {
    for (const el of content) {
      if (el.paragraph) {
        for (const e of (el.paragraph.elements as Json[] | undefined) ?? []) if (typeof e.textRun?.content === 'string') out += e.textRun.content;
      } else if (el.table) {
        for (const row of (el.table.tableRows as Json[] | undefined) ?? []) {
          for (const cell of (row.tableCells as Json[] | undefined) ?? []) { walk((cell.content as Json[] | undefined) ?? []); out += '\t'; }
          out += '\n';
        }
      }
    }
  };
  const walkTabs = (tabs: Json[]): void => {
    for (const tab of tabs) {
      const title = tab.tabProperties?.title;
      if (typeof title === 'string' && tabs.length > 1) out += `\n## ${title}\n`;
      walk((tab.documentTab?.body?.content as Json[] | undefined) ?? []);
      walkTabs((tab.childTabs as Json[] | undefined) ?? []);
    }
  };
  const tabs = doc.tabs as Json[] | undefined;
  if (tabs && tabs.length) walkTabs(tabs); else walk((doc.body?.content as Json[] | undefined) ?? []);
  return out.trim();
}

/** Prompt: which general facts from the team's (human-approved) reply are not yet in the knowledge base? */
export function learningPrompt(question: string, answer: string, knowledgeBase: string): { system: string; prompt: string } {
  const system = `You maintain the knowledge base of the Fulbright study tour team: confirmed, general facts used to answer attendees.
From the team's reply below, extract facts that are (1) general and reusable for other attendees or future tours, (2) NOT already contained in the knowledge base, and (3) free of personal data (no names of attendees, no emails, phone numbers, ID numbers or individual circumstances). Write each fact as one short, self-contained English sentence.
If there is nothing new, return an empty list. Respond ONLY with JSON: {"newFacts": [string]}`;
  const prompt = `KNOWLEDGE BASE:
${knowledgeBase.slice(0, 20000)}

ATTENDEE QUESTION:
${redact(question).slice(0, 3000)}

TEAM REPLY (approved):
${redact(answer).slice(0, 3000)}`;
  return { system, prompt };
}

/** The facts of the model's answer, without emails and ID/passport/phone-like numbers. */
export function parseFacts(text: string): string[] {
  const obj = extractJson<{ newFacts?: unknown }>(text);
  const list = Array.isArray(obj?.newFacts) ? obj!.newFacts : [];
  return list.filter((x): x is string => typeof x === 'string').map((x) => x.trim())
    .filter((x) => x !== '' && !/[^\s@]+@[^\s@]+\.[a-z]{2,}/i.test(x) && redact(x) === x);
}

/** Text block appended to the knowledge base document. */
export function appendix(facts: string[], day: string): string {
  return `\n\nAdded from email replies (${day}):\n${facts.map((f) => `• ${f}`).join('\n')}\n`;
}

export class KnowledgeBase {
  constructor(private p: Platform) {}

  private call(method: 'get' | 'post', url: string, body?: unknown): Json {
    const r = this.p.http({
      url, method, headers: { Authorization: `Bearer ${this.p.googleToken()}` },
      ...(body !== undefined ? { body: JSON.stringify(body), contentType: 'application/json' } : {}),
    });
    if (r.status >= 400) throw new HttpError('Google Docs', r.status, readableError(r.body));
    return r.body ? (JSON.parse(r.body) as Json) : {};
  }

  /** Plain text of the document (at most 20,000 characters are used by the prompts). */
  text(id: string): string {
    return textFromDocument(this.call('get', `https://docs.googleapis.com/v1/documents/${encodeURIComponent(id)}?includeTabsContent=true`));
  }

  /** Appends text at the end of the document (first tab). */
  append(id: string, text: string): void {
    this.call('post', `https://docs.googleapis.com/v1/documents/${encodeURIComponent(id)}:batchUpdate`,
      { requests: [{ insertText: { endOfSegmentLocation: {}, text } }] });
  }
}
