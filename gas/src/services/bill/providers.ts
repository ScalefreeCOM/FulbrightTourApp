import { AppError, HttpError, readableError } from '../../platform';
import type { Platform } from '../../platform';
import { PROP } from '../../core/config';
import type { AppConfig } from '../../core/config';
import type { ChatMessage, ChatPart, ChatTurn, Json, StopReason, ToolSpec } from '../../core/bill/types';
import { textOf, toolCallsOf } from '../../core/bill/types';

/**
 * Bill's connection to the AI, without streaming: one `generateContent` / `messages` request per round, with tool use.
 * Two adapters, Anthropic Messages (tool_use / tool_result) and Gemini (functionCall / functionResponse). Their own
 * code (not services/ai.ts, which only does plain text). The pure parts (request body, reply parsing) are exported
 * and tested without a network. Mirrors Services/ClaudeChat.swift and GeminiChat.swift.
 */

export interface ChatProvider {
  readonly name: string;
  send(system: string, messages: ChatMessage[], tools: ToolSpec[]): ChatTurn;
}

const RETRY = [429, 500, 502, 503, 504, 529];

function post(p: Platform, service: string, url: string, headers: Record<string, string>, body: Json): Json {
  for (let attempt = 0; ; attempt++) {
    const r = p.http({ url, method: 'post', headers, contentType: 'application/json', body: JSON.stringify(body) });
    if (r.status < 400) {
      try { return JSON.parse(r.body); } catch { throw new AppError(`${service} sent an unreadable answer. Please try again.`); }
    }
    if (RETRY.includes(r.status) && attempt < 1) { p.sleep(2000); continue; }
    if (r.status === 429 || r.status === 529) throw new AppError(`${service} is busy at the moment (${r.status}). Please try again shortly.`);
    throw new HttpError(service, r.status, readableError(r.body));
  }
}

// MARK: Claude

export function claudeMessages(messages: ChatMessage[]): Json[] {
  const out: { role: 'user' | 'assistant'; content: Json[] }[] = [];
  const push = (role: 'user' | 'assistant', blocks: Json[]) => {
    if (!blocks.length) return;
    const last = out[out.length - 1];
    if (last && last.role === role) last.content.push(...blocks); else out.push({ role, content: [...blocks] });
  };
  for (const m of messages) {
    if (m.role === 'assistant') {
      const blocks: Json[] = [];
      for (const p of m.parts) {
        if (p.type === 'text' && p.text !== '') blocks.push({ type: 'text', text: p.text });
        else if (p.type === 'toolCall') blocks.push({ type: 'tool_use', id: p.id, name: p.name, input: p.args && typeof p.args === 'object' ? p.args : {} });
      }
      push('assistant', blocks);
    } else if (m.role === 'user') {
      const blocks: Json[] = [];
      for (const p of m.parts) {
        if (p.type === 'text' && p.text !== '') blocks.push({ type: 'text', text: p.text });
        else if (p.type === 'toolResult') blocks.push({ type: 'tool_result', tool_use_id: p.id, content: p.content, ...(p.isError ? { is_error: true } : {}) });
      }
      push('user', blocks);
    } else {
      const t = textOf(m);
      if (t !== '') push('user', [{ type: 'text', text: `<app_context>\n${t}\n</app_context>` }]);
    }
  }
  // tool results must come first inside a user message
  for (const m of out) if (m.role === 'user') m.content.sort((a, b) => Number(b.type === 'tool_result') - Number(a.type === 'tool_result'));
  return out;
}

export function claudeBody(model: string, system: string, messages: ChatMessage[], tools: ToolSpec[]): Json {
  const b: Json = { model, max_tokens: 16000, system, messages: claudeMessages(messages) };
  if (tools.length) b.tools = tools.map((t) => ({ name: t.name, description: t.description, input_schema: t.inputSchema }));
  return b;
}

export function claudeTurn(r: Json): ChatTurn {
  const parts: ChatPart[] = [];
  for (const b of (r.content as Json[] | undefined) ?? []) {
    if (b.type === 'text' && typeof b.text === 'string') parts.push({ type: 'text', text: b.text });
    else if (b.type === 'tool_use') parts.push({ type: 'toolCall', id: String(b.id), name: String(b.name), args: b.input ?? {} });
  }
  let stop: StopReason;
  switch (r.stop_reason) {
    case 'tool_use': stop = 'toolCalls'; break;
    case 'refusal': stop = 'refused'; break;
    case 'max_tokens': case 'model_context_window_exceeded': stop = 'truncated'; break;
    default: stop = 'done';
  }
  const u = r.usage ?? {};
  return { parts, stop, tokens: (u.input_tokens ?? 0) + (u.output_tokens ?? 0) + (u.cache_creation_input_tokens ?? 0) + (u.cache_read_input_tokens ?? 0) };
}

export function createClaudeProvider(p: Platform, config: AppConfig): ChatProvider {
  return {
    name: 'Claude',
    send(system, messages, tools) {
      const key = p.scriptProps.get(PROP.claudeKey) ?? '';
      if (!key) throw new AppError('No Claude API key is set up for you (Settings → My API keys).');
      const r = post(p, 'Claude', 'https://api.anthropic.com/v1/messages', { 'x-api-key': key, 'anthropic-version': '2023-06-01' }, claudeBody(config.claudeModel, system, messages, tools));
      return claudeTurn(r);
    },
  };
}

// MARK: Gemini

/** Documented value for function calls the API did not produce (e.g. a chat begun with another model). */
export const FOREIGN_SIGNATURE = 'skip_thought_signature_validator';

function geminiResponse(content: string, isError: boolean): Json {
  let v: Json;
  try { v = JSON.parse(content); } catch { v = content; }
  if (isError) return { error: v };
  return v && typeof v === 'object' && !Array.isArray(v) ? v : { result: v };
}

export function geminiContents(messages: ChatMessage[]): Json[] {
  const out: { role: 'user' | 'model'; parts: Json[] }[] = [];
  const names = new Map<string, string>();
  const push = (role: 'user' | 'model', parts: Json[]) => {
    if (!parts.length) return;
    const last = out[out.length - 1];
    if (role === 'user' && last && last.role === 'user') last.parts.push(...parts); else out.push({ role, parts });
  };
  for (const m of messages) {
    if (m.role === 'user') {
      const parts: Json[] = [];
      for (const p of m.parts) {
        if (p.type === 'text' && p.text !== '') parts.push({ text: p.text });
        else if (p.type === 'toolResult') parts.push({ functionResponse: { id: p.id, name: names.get(p.id) ?? 'unknown', response: geminiResponse(p.content, p.isError) } });
      }
      push('user', parts);
    } else if (m.role === 'system') {
      const t = textOf(m);
      if (t !== '') push('user', [{ text: `<app_context>\n${t}\n</app_context>` }]);
    } else {
      for (const c of toolCallsOf(m)) names.set(c.id, c.name);
      if (m.raw && m.raw.length) { push('model', m.raw); continue; }
      const parts: Json[] = [];
      let signed = false;
      for (const p of m.parts) {
        if (p.type === 'text' && p.text !== '') parts.push({ text: p.text });
        else if (p.type === 'toolCall') {
          const part: Json = { functionCall: { id: p.id, name: p.name, args: p.args && typeof p.args === 'object' ? p.args : {} } };
          if (!signed) { part.thoughtSignature = FOREIGN_SIGNATURE; signed = true; }
          parts.push(part);
        }
      }
      push('model', parts);
    }
  }
  return out;
}

export function geminiBody(system: string, messages: ChatMessage[], tools: ToolSpec[]): Json {
  const b: Json = { systemInstruction: { parts: [{ text: system }] }, contents: geminiContents(messages) };
  if (tools.length) b.tools = [{ functionDeclarations: tools.map((t) => ({ name: t.name, description: t.description, parametersJsonSchema: t.inputSchema })) }];
  return b;
}

export function geminiTurn(r: Json, makeId: () => string): ChatTurn {
  const tokens = r.usageMetadata?.totalTokenCount ?? 0;
  if (r.promptFeedback?.blockReason) return { parts: [], stop: 'refused', tokens };
  const cand = (r.candidates as Json[] | undefined)?.[0];
  if (!cand) throw new AppError('Gemini returned no answer (it may have been blocked).');
  const raw: Json[] = [];
  const parts: ChatPart[] = [];
  for (const part of (cand.content?.parts as Json[] | undefined) ?? []) {
    const p: Json = { ...part };
    if (p.functionCall) {
      const call = { ...p.functionCall };
      if (!call.id) call.id = makeId();
      if (call.args === undefined) call.args = {};
      p.functionCall = call;
      raw.push(p);
      parts.push({ type: 'toolCall', id: call.id, name: String(call.name), args: call.args });
      continue;
    }
    raw.push(p);
    if (typeof p.text === 'string' && p.thought !== true && p.text !== '') {
      const last = parts[parts.length - 1];
      if (last && last.type === 'text') last.text += p.text; else parts.push({ type: 'text', text: p.text });
    }
  }
  const hasCalls = parts.some((x) => x.type === 'toolCall');
  const finish: string = cand.finishReason ?? 'STOP';
  let stop: StopReason;
  switch (finish) {
    case 'STOP': stop = hasCalls ? 'toolCalls' : 'done'; break;
    case 'MAX_TOKENS': stop = 'truncated'; break;
    case 'SAFETY': case 'RECITATION': case 'BLOCKLIST': case 'PROHIBITED_CONTENT': case 'SPII': case 'LANGUAGE': stop = 'refused'; break;
    case 'MALFORMED_FUNCTION_CALL': case 'UNEXPECTED_TOOL_CALL': case 'MALFORMED_RESPONSE':
      throw new AppError(`Gemini produced an invalid tool call (${finish}). Please try again or rephrase the request.`);
    case 'TOO_MANY_TOOL_CALLS': throw new AppError('Gemini tried to call too many tools at once. Please narrow the request.');
    default: stop = hasCalls ? 'toolCalls' : 'done';
  }
  return { parts, stop, tokens, raw };
}

export function createGeminiProvider(p: Platform, config: AppConfig): ChatProvider {
  return {
    name: 'Gemini',
    send(system, messages, tools) {
      const key = p.scriptProps.get(PROP.geminiKey) ?? '';
      if (!key) throw new AppError('No Gemini API key is set up for you (Settings → My API keys).');
      const r = post(p, 'Gemini', `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(config.geminiModel)}:generateContent`,
        { 'x-goog-api-key': key }, geminiBody(system, messages, tools));
      return geminiTurn(r, () => 'call_' + p.uuid());
    },
  };
}

export function createChatProvider(p: Platform, config: AppConfig): ChatProvider {
  return config.aiProvider === 'claude' ? createClaudeProvider(p, config) : createGeminiProvider(p, config);
}
