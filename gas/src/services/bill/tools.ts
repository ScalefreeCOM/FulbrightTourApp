import { AppError } from '../../platform';
import type { ActionPlan, ProgramScope, RecordTarget, ToolOutput, ToolSpec, Json } from '../../core/bill/types';
import { targetLabel } from '../../core/bill/types';

/** Passed to every tool: the unique id of the model's call (idempotency keys) and the selected program (null = none). */
export interface ToolCtx { callId: string; scope: ProgramScope | null }

export interface AssistantTool {
  spec: ToolSpec;
  /** Write tools: describes the change for the approval card. May read data (e.g. current values). */
  plan?(args: Json, tc: ToolCtx): ActionPlan;
  /** Runs the tool. Write tools receive the approved plan. */
  run(args: Json, plan: ActionPlan | null, tc: ToolCtx): ToolOutput;
}

/** One external service. Tools of a disconnected integration are still offered (the list must not change), but report that they are not connected. */
export interface Integration {
  /** Short lowercase id, also the tool name prefix. */
  id: string;
  displayName: string;
  isConnected: boolean;
  systemNotes: string;
  tools: AssistantTool[];
  /** For each target of this system that does NOT belong to the selected program, a reason the user can read. Fails closed. */
  scopeViolations(targets: RecordTarget[], scope: ProgramScope): string[];
}

export class ToolRegistry {
  constructor(public integrations: Integration[]) {}

  get connected(): Integration[] { return this.integrations.filter((i) => i.isConnected); }
  get tools(): AssistantTool[] { return this.integrations.flatMap((i) => i.tools); }
  tool(name: string): AssistantTool | undefined { return this.tools.find((t) => t.spec.name === name); }
  owner(toolName: string): Integration | undefined { return this.integrations.find((i) => toolName.startsWith(i.id + '_')); }
  integration(id: string): Integration | undefined { return this.connected.find((i) => i.id === id); }

  /** Reasons why a plan may not run in this scope. Empty = allowed. Fails closed: no program, no targets, or a target of an unknown or disconnected system are violations. */
  scopeViolations(plan: ActionPlan, scope: ProgramScope | null): string[] {
    if (!scope) return ['No program is selected on the page. Changes are only possible for the selected program.'];
    if (plan.targets.length === 0) return ['The change does not say which records it touches.'];
    const reasons: string[] = [];
    const bySystem = new Map<string, RecordTarget[]>();
    for (const t of plan.targets) bySystem.set(t.system, [...(bySystem.get(t.system) ?? []), t]);
    for (const system of [...bySystem.keys()].sort()) {
      const targets = bySystem.get(system)!;
      const i = this.integration(system);
      if (!i) { reasons.push(...targets.map((t) => `${targetLabel(t)}: ${system} is not connected`)); continue; }
      reasons.push(...i.scopeViolations(targets, scope));
    }
    return reasons;
  }

  /** Problems in the tool definitions: invalid or duplicate names, names without the integration prefix. */
  validationErrors(): string[] {
    const errors: string[] = [];
    const seen = new Set<string>();
    for (const i of this.integrations) {
      for (const t of i.tools) {
        const n = t.spec.name;
        if (!/^[A-Za-z0-9_]{1,64}$/.test(n)) errors.push(`${n}: invalid tool name`);
        if (!n.startsWith(i.id + '_')) errors.push(`${n}: should start with ${i.id}_`);
        if (seen.has(n)) errors.push(`${n}: duplicate tool name`);
        seen.add(n);
        if (t.spec.kind === 'write' && !t.plan) errors.push(`${n}: write tool without a plan`);
        if (t.spec.kind === 'read' && t.plan) errors.push(`${n}: read tool with a plan`);
        if (t.spec.inputSchema.type !== 'object') errors.push(`${n}: input schema must be an object`);
      }
    }
    return errors;
  }
}

/** Masks long alphanumeric tokens containing several digits (passport/ID/phone/IBAN-like). Mirrors Assistant.redact. */
export function redact(s: string): string {
  return s.replace(/\b(?=[A-Z0-9]*\d[A-Z0-9]*\d[A-Z0-9]*\d[A-Z0-9]*\d)[A-Z0-9]{6,}\b/gi, '[REDACTED]');
}

/**
 * Applies `sanitize` to the free text of a result: string values containing whitespace (mail bodies, document text,
 * notes). Single tokens (record ids, links, emails, dates) stay intact, because masking them would hide the ids the
 * model needs. Passport fields never reach a result in the first place (see the Salesforce guard).
 */
export function sanitizeText(v: Json, sanitize: (s: string) => string): Json {
  if (typeof v === 'string') return /\s/.test(v) ? sanitize(v) : v;
  if (Array.isArray(v)) return v.map((x) => sanitizeText(x, sanitize));
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, sanitizeText(x, sanitize)]));
  return v;
}

export const needString = (args: Json, key: string): string => {
  const v = args?.[key];
  return typeof v === 'string' ? v : '';
};

export { AppError };
