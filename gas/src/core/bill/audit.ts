/**
 * Audit trail of Bill's chats: every prompt and every answer becomes a completed Task (activity) on the program
 * (Campaign) selected when the prompt was sent, so the history is kept in the database. Bill may not change or delete
 * these Tasks. Mirrors Logic/BillAuditTrail.swift.
 */

/** Subjects of audit Tasks start with this; it is how they are recognised (and protected from Bill). */
export const AUDIT_SUBJECT_PREFIX = 'Bill ·';
/** Salesforce's limit for Task.Description is 32,000 characters. */
const DESCRIPTION_LIMIT = 31_000;

export type AuditKind = 'Prompt' | 'Answer';

export interface AuditEntry {
  kind: AuditKind;
  text: string;
  programId: string;
  chatId: string;
  provider: string;
  userName?: string;
  /** Answers: the tool calls Bill made ("salesforce_query: Queried Opportunity — 12 records"). */
  actions?: string[];
  /** Answers: how the answer ended if not normally. */
  note?: string;
  /** ISO 8601 */
  date: string;
}

export const isAuditSubject = (subject?: string | null): boolean => (subject ?? '').startsWith(AUDIT_SUBJECT_PREFIX);

/** "Bill · Prompt: Which host visits ..." (at most 255 characters, one line). */
export function auditSubject(e: AuditEntry): string {
  const firstLine = (e.text.split(/\r?\n/).find((l) => l.trim() !== '') ?? '').trim();
  const head = `${AUDIT_SUBJECT_PREFIX} ${e.kind}`;
  const s = firstLine === '' ? head : `${head}: ${firstLine}`;
  return s.length <= 255 ? s : s.slice(0, 254) + '…';
}

export function auditDescription(e: AuditEntry): string {
  let footer = '\n\n—\n';
  if (e.note) footer += `Note: ${e.note}\n`;
  if (e.actions && e.actions.length) footer += 'Actions:\n' + e.actions.map((a) => `- ${a}`).join('\n') + '\n';
  footer += `${e.kind === 'Prompt' ? 'Asked by' : 'Answered for'}: ${e.userName ?? 'unknown user'} · `;
  footer += `AI: ${e.provider} · Chat: ${e.chatId} · ${e.date}\n`;
  footer += 'Recorded by the Fulbright Study Tours app (Bill audit trail).';
  const room = DESCRIPTION_LIMIT - footer.length;
  const body = e.text === '' ? '(no text)' : e.text;
  const text = body.length <= room ? body : body.slice(0, Math.max(0, room - 40)) + '\n[… shortened to fit Salesforce]';
  return text + footer;
}

/** The Task's fields: completed, linked to the program, dated today. `values` come from the mapping (task.completedValue, task.priorityValue). */
export function auditTaskFields(e: AuditEntry, values: { completed: string; priority: string }): Record<string, string> {
  return {
    WhatId: e.programId,
    Subject: auditSubject(e),
    Description: auditDescription(e),
    Status: values.completed,
    Priority: values.priority,
    ActivityDate: e.date.slice(0, 10),
  };
}
