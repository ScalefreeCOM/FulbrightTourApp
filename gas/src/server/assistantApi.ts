import { AppError } from '../platform';
import type { HandlerMap } from './registry';
import { need } from './registry';
import type { Ctx } from './registry';
import { loadProgram } from '../services/salesforceProgram';
import { SFIds } from '../core/bill/recordIds';
import type { ApprovalDecision, ChatMessage, ProgramScope } from '../core/bill/types';
import { contextNote, formatToday, greeting, SUGGESTED_PROMPTS, systemPrompt } from '../core/bill/persona';
import { answerAfterLastPrompt, lastContextNote, newItems, sanitizeHistory, trimHistory } from '../core/bill/conversation';
import { auditTaskFields } from '../core/bill/audit';
import type { AuditEntry } from '../core/bill/audit';
import { createChatProvider } from '../services/bill/providers';
import { ChatEngine } from '../services/bill/engine';
import type { ChatEnd } from '../services/bill/engine';
import { buildRegistry, integrationStatus, stripeMode } from '../services/bill/index';

/**
 * Bill, the assistant, as a request/response chat. Each `callApi` is one Apps Script execution of at most six minutes
 * and there is no streaming, so `billSend` runs the tool loop for a few rounds (about four minutes at most) and returns
 * what happened. The conversation is held by the page and sent back with every call (`history`, trimmed here);
 * nothing is stored on the server, because it can contain member data.
 */

const MAX_TEXT = 8_000;
const HISTORY_CHARS = 150_000;

const FINISHED: ChatEnd[] = ['completed', 'refused', 'truncated', 'failed'];

function scopeOf(ctx: Ctx, programId: unknown): ProgramScope | null {
  if (typeof programId !== 'string' || programId === '') return null;
  if (!SFIds.isValid(programId)) throw new AppError('The program id is not valid.');
  if (!ctx.sf.isConnected) return null;
  const p = loadProgram(ctx.sf, programId);
  return { programId: p.id, programName: p.name, driveFolderId: p.driveFolder || undefined };
}

function decisionsOf(raw: unknown): ApprovalDecision[] {
  if (!Array.isArray(raw)) return [];
  return raw.filter((d) => d && typeof d.id === 'string' && (d.decision === 'approved' || d.decision === 'rejected'))
    .map((d) => ({ id: d.id as string, decision: d.decision as 'approved' | 'rejected', planHash: typeof d.planHash === 'string' ? d.planHash : undefined }));
}

/** One audit Task per prompt and per answer on the program. A failure never stops the chat. */
function recordAudit(ctx: Ctx, entry: AuditEntry): void {
  try {
    const f = auditTaskFields(entry, { completed: ctx.mapping.get('task.completedValue'), priority: ctx.mapping.get('task.priorityValue') });
    ctx.sf.call('POST', '/sobjects/Task', f);
  } catch {
    ctx.platform.log(`bill audit: ${entry.kind} not saved to the program's history`);
  }
}

export const assistantApi: HandlerMap = {
  /** Which integrations are available (keys present), never the keys themselves. */
  billStatus: (ctx) => ({
    provider: ctx.ai.name,
    aiConfigured: ctx.ai.isConfigured,
    integrations: integrationStatus(ctx),
    stripeMode: stripeMode(ctx),
    greeting: greeting(Number(new Intl.DateTimeFormat('en-GB', { timeZone: 'Europe/Brussels', hour: 'numeric', hour12: false }).format(ctx.platform.now())) % 24),
    suggestions: SUGGESTED_PROMPTS,
  }),

  /**
   * args: {programId?, conversationId, text, history?, approvals?, readOnly?}
   *  - history: the messages returned by earlier calls, in order (the page appends each answer's `messages`).
   *  - text: the user's message; empty to answer approval cards (`approvals`) or to continue after a time limit.
   *  - approvals: [{id, decision: 'approved' | 'rejected', planHash}] for every card shown, answered together.
   *  - readOnly: the page's read-only switch (default true: nothing can be changed).
   * returns {messages (append to the history), items (new lines for the chat), pendingApprovals, done, end, error?}
   */
  billSend: (ctx, args) => {
    const started = ctx.platform.now().getTime();
    const text = typeof args?.text === 'string' ? args.text.trim().slice(0, MAX_TEXT) : '';
    const conversationId = need(args, 'conversationId').slice(0, 64);
    const decisions = decisionsOf(args?.approvals);
    const readOnly = args?.readOnly !== false;
    if (!ctx.ai.isConfigured) throw new AppError(`No ${ctx.ai.name} API key is set up for you (Settings → My API keys).`);

    const scope = scopeOf(ctx, args?.programId);
    const registry = buildRegistry(ctx);
    const history: ChatMessage[] = trimHistory(sanitizeHistory(args?.history), HISTORY_CHARS);
    const note = contextNote({
      programName: scope?.programName, programId: scope?.programId, today: formatToday(ctx.platform.now()), allowsChanges: !readOnly,
    }, registry.connected.map((i) => i.displayName));

    const audit = (kind: 'Prompt' | 'Answer', body: string, extra: Partial<AuditEntry> = {}) => {
      if (!scope || !ctx.sf.isConnected) return;
      recordAudit(ctx, { kind, text: body, programId: scope.programId, chatId: conversationId, provider: ctx.ai.name, userName: ctx.userEmail, date: ctx.platform.now().toISOString(), ...extra });
    };
    if (text) audit('Prompt', text);

    const engine = new ChatEngine({
      platform: ctx.platform, provider: createChatProvider(ctx.platform, ctx.config), registry,
      system: systemPrompt(registry.integrations.map((i) => ({ displayName: i.displayName, notes: i.systemNotes }))),
      scope, readOnly, startedAt: started,
    });
    const result = engine.run({ history, text, contextNote: note, lastContextNote: lastContextNote(history), decisions });

    const done = FINISHED.includes(result.end);
    if (done && (text || history.length)) {
      const { text: answer, actions } = answerAfterLastPrompt([...history, ...result.messages]);
      if (answer || actions.length) {
        audit('Answer', answer, { actions, note: result.end === 'failed' ? 'The answer ended with an error.' : result.end === 'refused' ? 'The AI declined to answer.' : result.end === 'truncated' ? 'The answer was cut off.' : undefined });
      }
    }
    ctx.platform.log(`bill: ${result.end}, ${result.messages.length} messages, ${result.pending.length} pending`);
    return {
      messages: result.messages,
      items: newItems(history, result.messages),
      pendingApprovals: result.pending,
      done,
      end: result.end,
      ...(result.error ? { error: result.error } : {}),
    };
  },
};
