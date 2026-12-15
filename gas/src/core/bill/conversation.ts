import type { ChatMessage, ChatPart, DisplayItem } from './types';
import { textOf, toolCallsOf } from './types';

/**
 * The rules around Bill's history: what is sent to the AI, what the page shows, how the history is trimmed and kept
 * valid. The history is held by the page and sent back with every call; nothing is stored on the server. Pure and
 * unit-tested (mirrors Logic/BillConversation.swift).
 */

type ToolResult = Extract<ChatPart, { type: 'toolResult' }>;

const resultsIn = (messages: ChatMessage[]): Map<string, ToolResult> => {
  const m = new Map<string, ToolResult>();
  for (const msg of messages) for (const p of msg.parts) if (p.type === 'toolResult') m.set(p.id, p);
  return m;
};

/** The tool calls of the last assistant message that have no result yet (waiting for an approval). */
export function unresolvedCalls(history: ChatMessage[]): Extract<ChatPart, { type: 'toolCall' }>[] {
  let i = history.length - 1;
  while (i >= 0 && history[i].role !== 'assistant') {
    // Anything after the last assistant message other than a context note means that message was answered.
    if (history[i].role !== 'system') return [];
    i--;
  }
  if (i < 0) return [];
  const done = resultsIn(history.slice(i + 1));
  return toolCallsOf(history[i]).filter((c) => !done.has(c.id));
}

/** A history that is valid for the providers: every tool call that is not the trailing unresolved one has a result. */
export function repairHistory(history: ChatMessage[]): ChatMessage[] {
  const out: ChatMessage[] = [];
  const all = resultsIn(history);
  let lastAssistant = -1;
  history.forEach((m, i) => { if (m.role === 'assistant') lastAssistant = i; });
  history.forEach((m, i) => {
    if (m.role === 'user' && m.parts.every((p) => p.type === 'toolResult')) {
      // results without a call before them are dropped
      const calls = new Set(out.flatMap((x) => (x.role === 'assistant' ? toolCallsOf(x).map((c) => c.id) : [])));
      const parts = m.parts.filter((p) => p.type === 'toolResult' && calls.has(p.id));
      if (parts.length) out.push({ ...m, parts });
      return;
    }
    out.push(m);
    if (m.role === 'assistant' && i !== lastAssistant) {
      const missing = toolCallsOf(m).filter((c) => !all.has(c.id));
      if (missing.length) {
        out.push({
          role: 'user',
          parts: missing.map((c) => ({
            type: 'toolResult' as const, id: c.id, isError: true,
            content: '{"error":"This request did not finish. Nothing was changed."}', summary: 'Not run', links: [],
          })),
        });
      }
    }
  });
  return out;
}

/** Longer old tool results are cut, so a long chat stays within the context window. */
function shrinkOldResults(history: ChatMessage[], keepLast: number, limit: number): ChatMessage[] {
  return history.map((m, i) => {
    if (i >= history.length - keepLast || m.role !== 'user') return m;
    if (!m.parts.some((p) => p.type === 'toolResult' && p.content.length > limit)) return m;
    return {
      ...m,
      parts: m.parts.map((p) => (p.type === 'toolResult' && p.content.length > limit
        ? { ...p, content: p.content.slice(0, limit) + '\n[Earlier result shortened. Ask for it again if needed.]' }
        : p)),
    };
  });
}

const isUserText = (m: ChatMessage): boolean => m.role === 'user' && m.parts.some((p) => p.type === 'text' && p.text !== '');

/** Size of the history in characters (JSON). */
export const historySize = (h: ChatMessage[]): number => JSON.stringify(h).length;

/**
 * Keeps the history within `maxChars`: old tool results shrink first, then the oldest exchanges (from one user message
 * to the next) are dropped. The result starts at a user message and keeps every tool call together with its results.
 */
export function trimHistory(history: ChatMessage[], maxChars = 150_000, keepLast = 6, resultLimit = 2_000): ChatMessage[] {
  let h = repairHistory(history);
  if (historySize(h) <= maxChars) return h;
  h = shrinkOldResults(h, keepLast, resultLimit);
  while (historySize(h) > maxChars) {
    const next = h.findIndex((m, i) => i > 0 && isUserText(m));
    if (next < 0) break;
    h = h.slice(next);
  }
  while (h.length && !isUserText(h[0])) h = h.slice(1);
  return h;
}

/** The latest context note in the history (the page sends it back as a `system` message). */
export const lastContextNote = (history: ChatMessage[]): string | undefined => {
  for (let i = history.length - 1; i >= 0; i--) if (history[i].role === 'system') return textOf(history[i]);
  return undefined;
};

/**
 * User messages, Bill's text and one line per tool call; context notes and raw tool results are hidden. Tool calls
 * without a result yet (waiting for an approval) are left out; they appear once they are resolved.
 */
export function displayItems(messages: ChatMessage[]): DisplayItem[] {
  const results = resultsIn(messages);
  const out: DisplayItem[] = [];
  for (const m of messages) {
    if (m.role === 'system') continue;
    if (m.role === 'user') {
      const t = textOf(m);
      if (t !== '') out.push({ kind: 'user', text: t });
      continue;
    }
    let text = '';
    const flush = () => { if (text.trim() !== '') out.push({ kind: 'bill', text }); text = ''; };
    for (const p of m.parts) {
      if (p.type === 'text') text += p.text;
      else if (p.type === 'toolCall') {
        const r = results.get(p.id);
        if (!r) continue;
        flush();
        out.push({ kind: 'tool', name: p.name, summary: r.summary ?? p.name, links: r.links ?? [], isError: r.isError });
      }
    }
    flush();
  }
  return out;
}

/** What the page has not seen yet: the display items of `history + added` beyond those of `history`. */
export function newItems(history: ChatMessage[], added: ChatMessage[]): DisplayItem[] {
  return displayItems([...history, ...added]).slice(displayItems(history).length).filter((i) => i.kind !== 'user');
}

const str = (v: unknown, max = 200_000): string => (typeof v === 'string' ? v.slice(0, max) : '');

/** The history as the page sent it, reduced to the known shapes (anything else is dropped). */
export function sanitizeHistory(raw: unknown): ChatMessage[] {
  if (!Array.isArray(raw)) return [];
  const out: ChatMessage[] = [];
  for (const m of raw.slice(-400)) {
    if (!m || typeof m !== 'object' || !['user', 'assistant', 'system'].includes((m as any).role) || !Array.isArray((m as any).parts)) continue;
    const parts: ChatPart[] = [];
    for (const p of (m as any).parts) {
      if (p?.type === 'text') parts.push({ type: 'text', text: str(p.text) });
      else if (p?.type === 'toolCall' && typeof p.id === 'string' && typeof p.name === 'string') parts.push({ type: 'toolCall', id: p.id.slice(0, 200), name: p.name.slice(0, 80), args: p.args && typeof p.args === 'object' ? p.args : {} });
      else if (p?.type === 'toolResult' && typeof p.id === 'string') {
        parts.push({
          type: 'toolResult', id: p.id.slice(0, 200), content: str(p.content), isError: p.isError === true,
          summary: str(p.summary, 400),
          links: Array.isArray(p.links) ? p.links.filter((l: any) => typeof l?.url === 'string').slice(0, 10).map((l: any) => ({ title: str(l.title, 200), url: str(l.url, 500) })) : [],
        });
      }
    }
    if (!parts.length) continue;
    const msg: ChatMessage = { role: (m as any).role, parts };
    if (Array.isArray((m as any).raw)) msg.raw = (m as any).raw;
    out.push(msg);
  }
  return out;
}

/** What Bill answered after the last user message: his text and the tool calls with what came of them (for the audit trail). */
export function answerAfterLastPrompt(messages: ChatMessage[]): { text: string; actions: string[] } {
  let start = -1;
  messages.forEach((m, i) => { if (isUserText(m)) start = i; });
  const results = resultsIn(messages);
  const texts: string[] = [];
  const actions: string[] = [];
  for (const m of messages.slice(start + 1)) {
    if (m.role !== 'assistant') continue;
    const t = textOf(m).trim();
    if (t !== '') texts.push(t);
    for (const c of toolCallsOf(m)) {
      const r = results.get(c.id);
      actions.push(`${c.name}: ${r?.summary ?? 'no result'}${r?.isError ? ' (failed)' : ''}`);
    }
  }
  return { text: texts.join('\n\n'), actions };
}

/** First line of a prompt, at most 60 characters. */
export function chatTitle(prompt: string): string {
  const line = (prompt.split(/\r?\n/)[0] ?? '').trim();
  if (line === '') return 'New chat';
  return line.length <= 60 ? line : line.slice(0, 59).trim() + '…';
}
