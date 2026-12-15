/**
 * Plain, JSON-safe types of Bill's chat. The conversation lives on the page and travels with every call
 * (`history`), so everything here must survive `JSON.stringify`.
 */

export type Json = any;

/** A link shown below a tool line (Salesforce record, Drive file ...). */
export interface ToolLink { title: string; url: string }

export type ToolKind = 'read' | 'write';

/** What the model sees of a tool. */
export interface ToolSpec {
  /** `<integration>_<action>`, e.g. `salesforce_query`. Letters, digits and underscores only. */
  name: string;
  description: string;
  /** JSON Schema of the arguments (an object schema). */
  inputSchema: { type: 'object'; properties?: Record<string, Json>; required?: string[]; additionalProperties?: boolean };
  kind: ToolKind;
}

/** The program selected on the page. Bill may read anything (except blocked personal data) but only change this program. */
export interface ProgramScope { programId: string; programName: string; driveFolderId?: string }

export type RecordTarget =
  | { kind: 'existing'; system: string; object: string; id: string }
  | { kind: 'new'; system: string; object: string; fields: Record<string, Json> };

export const targetLabel = (t: RecordTarget): string => (t.kind === 'existing' ? `${t.object} ${t.id}` : `new ${t.object}`);

/** One line of an approval card: which record and field changes, from what to what. */
export interface ChangeRow { object: string; record: string; field?: string; old?: string; new?: string }

/** What a write tool is about to do. Shown on the approval card; the change that runs is exactly this plan. */
export interface ActionPlan {
  title: string;
  rows: ChangeRow[];
  warnings: string[];
  /** Every record the change touches. Must not be empty. */
  targets: RecordTarget[];
  /** Whatever `run` needs (resolved ids, old values ...). Never shown, never sent to the page. */
  payload: Json;
}

export interface ToolOutput { content: Json; summary: string; links?: ToolLink[] }

// MARK: Messages

export type ChatPart =
  | { type: 'text'; text: string }
  | { type: 'toolCall'; id: string; name: string; args: Json }
  /** `content` is the JSON text sent to the model; `summary` and `links` are what the chat shows. */
  | { type: 'toolResult'; id: string; content: string; isError: boolean; summary?: string; links?: ToolLink[] };

export interface ChatMessage {
  /** `system` = a context note from the app (date, program, mode), sent along as context text. */
  role: 'user' | 'assistant' | 'system';
  parts: ChatPart[];
  /** Gemini only: the reply's raw parts (thought signatures must be replayed unchanged). */
  raw?: Json[];
}

export type StopReason = 'done' | 'toolCalls' | 'refused' | 'truncated';

export interface ChatTurn { parts: ChatPart[]; stop: StopReason; tokens: number; raw?: Json[] }

/** A change waiting for the user's decision (the card on the page). Ids are Salesforce-free: names only. */
export interface PendingApproval {
  /** The tool call id; the page answers with it. */
  id: string;
  tool: string;
  title: string;
  rows: ChangeRow[];
  warnings: string[];
  /** Fingerprint of title, rows and warnings. An approval is only valid for the plan it was given for. */
  planHash: string;
}

export interface ApprovalDecision { id: string; decision: 'approved' | 'rejected'; planHash?: string }

/** One row of the chat view. */
export type DisplayItem =
  | { kind: 'user'; text: string }
  | { kind: 'bill'; text: string }
  | { kind: 'tool'; name: string; summary: string; links: ToolLink[]; isError: boolean };

export const textOf = (m: ChatMessage): string =>
  m.parts.filter((p): p is Extract<ChatPart, { type: 'text' }> => p.type === 'text').map((p) => p.text).join('');

export const toolCallsOf = (m: ChatMessage): Extract<ChatPart, { type: 'toolCall' }>[] =>
  m.parts.filter((p): p is Extract<ChatPart, { type: 'toolCall' }> => p.type === 'toolCall');
