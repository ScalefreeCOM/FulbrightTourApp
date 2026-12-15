import { AppError, HttpError } from '../../platform';
import type { Platform } from '../../platform';
import type { ActionPlan, ApprovalDecision, ChatMessage, ChatPart, Json, PendingApproval, ProgramScope, ToolLink } from '../../core/bill/types';
import { toolCallsOf } from '../../core/bill/types';
import { scrubIds } from '../../core/bill/recordIds';
import { unresolvedCalls } from '../../core/bill/conversation';
import type { ChatProvider } from './providers';
import { redact, sanitizeText } from './tools';
import type { AssistantTool, ToolCtx, ToolRegistry } from './tools';

/**
 * The tool loop, without streaming: ask the model, run the tools it asks for (write tools only after the user's
 * approval), send the results back, until the model is done, a change waits for approval, or the round / time budget is
 * used up (one Apps Script execution is at most six minutes). No UI and no network of its own beyond the provider and
 * the tools, so it is tested with a scripted provider. Mirrors Logic/ChatEngine.swift.
 */

type ToolCall = Extract<ChatPart, { type: 'toolCall' }>;
type ToolResultPart = Extract<ChatPart, { type: 'toolResult' }>;

export type ChatEnd = 'completed' | 'approval' | 'roundLimit' | 'timeLimit' | 'refused' | 'truncated' | 'failed';

export interface EngineOptions {
  platform: Platform;
  provider: ChatProvider;
  registry: ToolRegistry;
  system: string;
  /** The program selected on the page. Reads are unrestricted; changes only for records of this program. Null = no changes at all. */
  scope: ProgramScope | null;
  /** The read-only switch (default true). Read when a change would be planned and again right before it runs. */
  readOnly: boolean;
  /** Model requests per call. */
  maxRounds?: number;
  /** No new model request is started after this many milliseconds since `startedAt`. */
  budgetMs?: number;
  /** Longer tool results are cut, with a note asking the model to narrow the request. */
  maxResultChars?: number;
  startedAt?: number;
}

export interface EngineInput {
  /** History as the page sent it (already repaired and trimmed). */
  history: ChatMessage[];
  /** The user's new text; empty when only answering approval cards or continuing. */
  text: string;
  /** Context note to add before the user's text when it differs from the last one in the history. */
  contextNote: string;
  lastContextNote?: string;
  decisions: ApprovalDecision[];
}

export interface EngineResult {
  /** Messages added to the history, in order. Always leaves the history valid for the next request. */
  messages: ChatMessage[];
  pending: PendingApproval[];
  end: ChatEnd;
  error?: string;
  tokens: number;
}

const READ_ONLY_RESULT = {
  error: 'read_only_mode',
  note: "Bill is in read-only mode, so nothing was changed. Only the user can allow changes, with the switch on Bill's page; you cannot switch it. If the change is wanted, describe it and ask the user to allow changes, then try again.",
};

/** Fingerprint of what the user sees on a card; an approval is only valid for the plan it was given for. */
export function planFingerprint(platform: Platform, card: { title: string; rows: unknown; warnings: unknown }): string {
  return platform.sha256Base64Url(JSON.stringify([card.title, card.rows, card.warnings]));
}

/** Basic check before a tool runs: arguments must be an object with every required key. */
export function argumentProblem(args: Json, schema: { required?: string[] }): Json | null {
  if (!args || typeof args !== 'object' || Array.isArray(args)) return { error: 'The tool input was not a JSON object. Send the call again.' };
  const missing = (schema.required ?? []).filter((k) => args[k] === undefined || args[k] === null);
  return missing.length ? { error: `Missing required argument(s): ${missing.join(', ')}.` } : null;
}

interface Prepared {
  call: ToolCall;
  tool?: AssistantTool;
  early?: ToolResultPart;
  plan?: ActionPlan;
}

export class ChatEngine {
  private readonly maxRounds: number;
  private readonly budgetMs: number;
  private readonly maxChars: number;
  private readonly startedAt: number;
  private tokens = 0;

  constructor(private o: EngineOptions) {
    this.maxRounds = o.maxRounds ?? 12;
    this.budgetMs = o.budgetMs ?? 200_000;
    this.maxChars = o.maxResultChars ?? 30_000;
    this.startedAt = o.startedAt ?? o.platform.now().getTime();
  }

  private elapsed(): number { return this.o.platform.now().getTime() - this.startedAt; }

  run(input: EngineInput): EngineResult {
    const messages = [...input.history];
    const added: ChatMessage[] = [];
    const add = (m: ChatMessage) => { messages.push(m); added.push(m); };
    const result = (end: ChatEnd, pending: PendingApproval[] = [], error?: string): EngineResult => ({ messages: added, pending, end, error, tokens: this.tokens });

    try {
      // 1. Cards the user answered (or left open by sending a new message).
      const open = unresolvedCalls(messages);
      if (open.length) {
        const r = this.processCalls(open, input.decisions, input.text !== '');
        if (r.pending.length) return result('approval', r.pending);
        add({ role: 'user', parts: r.results });
      }
      // 2. The user's message (with a fresh context note when something changed).
      if (input.text !== '') {
        if (input.contextNote !== input.lastContextNote) add({ role: 'system', parts: [{ type: 'text', text: input.contextNote }] });
        add({ role: 'user', parts: [{ type: 'text', text: input.text }] });
      } else if (!messages.length || messages[messages.length - 1].role === 'assistant') {
        return result('completed');
      }

      // 3. The loop.
      for (let round = 0; round < this.maxRounds; round++) {
        if (this.elapsed() > this.budgetMs) return result('timeLimit');
        const turn = this.o.provider.send(this.o.system, messages, this.o.registry.tools.map((t) => t.spec));
        this.tokens += turn.tokens;

        // A cut-off or refused reply may hold incomplete tool calls; keep only its text so the history stays valid.
        let parts = turn.parts;
        let raw = turn.raw;
        if (turn.stop === 'truncated' || turn.stop === 'refused') { parts = parts.filter((p) => p.type !== 'toolCall'); raw = undefined; }
        const reply: ChatMessage = { role: 'assistant', parts, ...(raw ? { raw } : {}) };
        if (parts.length) add(reply);
        if (turn.stop === 'refused') return result('refused');
        if (turn.stop === 'truncated') return result('truncated');
        const calls = toolCallsOf(reply);
        if (calls.length === 0) return result('completed');

        const r = this.processCalls(calls, [], false);
        if (r.pending.length) return result('approval', r.pending);
        add({ role: 'user', parts: r.results });
      }
      return result('roundLimit');
    } catch (e) {
      if (e instanceof AppError || e instanceof HttpError) return result('failed', [], e.message);
      throw e;
    }
  }

  // MARK: Tools

  private finish(call: ToolCall, content: Json, summary: string, isError: boolean, links: ToolLink[] = []): ToolResultPart {
    this.o.platform.log(`bill tool ${call.name}: ${isError ? 'error' : 'ok'}`);
    let text = JSON.stringify(sanitizeText(content, redact));
    if (text.length > this.maxChars) {
      text = text.slice(0, this.maxChars) + `\n[Result truncated after ${this.maxChars} characters. Narrow the request (fewer fields, a filter or a LIMIT) to see the rest.]`;
    }
    return {
      type: 'toolResult', id: call.id, content: text, isError,
      summary: scrubIds(summary).slice(0, 400),
      links: links.map((l) => ({ title: scrubIds(l.title), url: l.url })),
    };
  }

  private toolCtx(call: ToolCall): ToolCtx { return { callId: call.id, scope: this.o.scope }; }

  /**
   * Runs the calls of one assistant message. Changes are planned first; when a change needs a decision that has not been
   * given, nothing runs at all and the cards are returned (all-or-nothing, so no half-finished message).
   */
  private processCalls(calls: ToolCall[], decisions: ApprovalDecision[], abandon: boolean): { results: ToolResultPart[]; pending: PendingApproval[] } {
    const { registry, scope, platform } = this.o;
    const prepared: Prepared[] = [];
    const pending: PendingApproval[] = [];

    for (const call of calls) {
      const early = (content: Json, summary: string, isError = true): Prepared => ({ call, early: this.finish(call, content, summary, isError) });
      const tool = registry.tool(call.name);
      if (!tool) { prepared.push(early({ error: `Unknown tool ${call.name}.` }, `Unknown tool ${call.name}`)); continue; }
      const owner = registry.owner(call.name);
      if (owner && !owner.isConnected) {
        prepared.push(early({ error: `${owner.displayName} is not connected. The user can connect it on the Settings page.` }, `${owner.displayName} is not connected`));
        continue;
      }
      const problem = argumentProblem(call.args, tool.spec.inputSchema);
      if (problem) { prepared.push(early(problem, `Invalid arguments for ${call.name}`)); continue; }

      if (tool.spec.kind === 'read') { prepared.push({ call, tool }); continue; }

      // A change.
      if (this.o.readOnly) { prepared.push(early(READ_ONLY_RESULT, 'Not changed: read-only mode')); continue; }
      let plan: ActionPlan;
      try {
        if (!tool.plan) throw new AppError('This tool cannot describe its change.');
        plan = tool.plan(call.args, this.toolCtx(call));
      } catch (e) {
        const msg = this.errorText(e, call.name);
        prepared.push(early({ error: msg }, msg));
        continue;
      }
      plan = { ...plan, title: scrubIds(plan.title), warnings: plan.warnings.map(scrubIds) };
      const violations = registry.scopeViolations(plan, scope).map(scrubIds);
      if (violations.length) {
        prepared.push(early({
          error: 'outside_selected_program', selected_program: scope ? `"${scope.programName}"` : 'none', reasons: violations,
          note: 'Only records of the selected program can be changed; everything else is read-only. To change another program, the user must select it on the page first.',
        }, `Blocked: outside the selected program (${violations.length} record${violations.length === 1 ? '' : 's'})`));
        continue;
      }
      const card = { id: call.id, tool: call.name, title: plan.title, rows: plan.rows, warnings: plan.warnings };
      const planHash = planFingerprint(platform, card);
      const d = decisions.find((x) => x.id === call.id);
      if (d?.decision === 'rejected') {
        prepared.push({ call, early: this.finish(call, { status: 'rejected_by_user', note: 'The user declined this change. Do not retry it unless asked.' }, `Declined: ${plan.title}`, false) });
      } else if (d?.decision === 'approved') {
        if (d.planHash !== planHash) {
          prepared.push(early({ error: 'plan_changed', note: 'The proposed change is no longer the one the user approved (the data changed in the meantime). Nothing was changed. Describe the change again so the user can approve it anew.' }, 'Not changed: the proposal changed after it was shown'));
        } else prepared.push({ call, tool, plan });
      } else if (abandon) {
        prepared.push(early({ status: 'not_decided', note: 'The user went on without deciding on this change. Nothing was changed. Do not retry it unless asked.' }, `Not decided: ${plan.title}`));
      } else {
        pending.push({ ...card, planHash });
      }
    }
    if (pending.length) return { results: [], pending };

    const results: ToolResultPart[] = [];
    for (const p of prepared) {
      if (p.early) { results.push(p.early); continue; }
      const { call, tool, plan } = p;
      try {
        if (plan && this.o.readOnly) { results.push(this.finish(call, READ_ONLY_RESULT, 'Not changed: read-only mode', true)); continue; }
        platform.log(`bill tool ${call.name}${plan ? ` (approved change, ${plan.rows.length} rows)` : ''}`);
        const out = tool!.run(call.args, plan ?? null, this.toolCtx(call));
        results.push(this.finish(call, out.content, out.summary, false, out.links ?? []));
      } catch (e) {
        const msg = this.errorText(e, call.name);
        results.push(this.finish(call, { error: msg }, msg, true));
      }
    }
    return { results, pending: [] };
  }

  private errorText(e: unknown, tool: string): string {
    if (e instanceof AppError || e instanceof HttpError) return e.message;
    this.o.platform.log(`bill tool ${tool} failed: ${e instanceof Error ? e.name : 'error'}`);
    return 'The tool failed unexpectedly. Nothing was changed.';
  }
}
