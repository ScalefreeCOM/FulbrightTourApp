import { AppError, HttpError, readableError } from '../platform';
import type { Platform } from '../platform';
import { PROP } from '../core/config';
import type { AppConfig } from '../core/config';

/** One image for the model (a reduced preview, base64 without the data: prefix). */
export interface AiImage { mimeType: string; base64: string }

export interface AiRequest {
  system?: string;
  prompt: string;
  images?: AiImage[];
  /** Ask for a JSON answer (the caller still parses defensively). */
  json?: boolean;
  maxTokens?: number;
}

export interface AiClient {
  readonly name: string;
  readonly isConfigured: boolean;
  /** One question, one text answer. Throws AppError with a readable message. */
  generate(req: AiRequest): string;
}

type Json = Record<string, any>;

function check(service: string, status: number, body: string): void {
  if (status < 400) return;
  throw new HttpError(service, status, readableError(body));
}

export function createGemini(p: Platform, model: string): AiClient {
  const key = () => p.scriptProps.get(PROP.geminiKey) ?? '';
  return {
    name: 'Gemini',
    get isConfigured() { return key() !== ''; },
    generate(req) {
      if (!key()) throw new AppError('No Gemini API key is set up for you (Settings → My API keys).');
      const parts: Json[] = [{ text: req.prompt }];
      for (const img of req.images ?? []) parts.push({ inlineData: { mimeType: img.mimeType, data: img.base64 } });
      const body: Json = { contents: [{ role: 'user', parts }] };
      if (req.system) body.systemInstruction = { parts: [{ text: req.system }] };
      const gen: Json = {};
      if (req.json) gen.responseMimeType = 'application/json';
      if (req.maxTokens) gen.maxOutputTokens = req.maxTokens;
      if (Object.keys(gen).length) body.generationConfig = gen;
      const r = p.http({
        url: `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent`,
        method: 'post', headers: { 'x-goog-api-key': key() }, contentType: 'application/json', body: JSON.stringify(body),
      });
      check('Gemini', r.status, r.body);
      const obj = JSON.parse(r.body) as Json;
      const text = ((obj.candidates?.[0]?.content?.parts as Json[] | undefined) ?? []).map((x) => (typeof x.text === 'string' ? x.text : '')).join('');
      if (!text) throw new AppError('Gemini returned no text (the answer may have been blocked).');
      return text;
    },
  };
}

export function createClaude(p: Platform, model: string): AiClient {
  const key = () => p.scriptProps.get(PROP.claudeKey) ?? '';
  return {
    name: 'Claude',
    get isConfigured() { return key() !== ''; },
    generate(req) {
      if (!key()) throw new AppError('No Claude API key is set up for you (Settings → My API keys).');
      const content: Json[] = [];
      for (const img of req.images ?? []) content.push({ type: 'image', source: { type: 'base64', media_type: img.mimeType, data: img.base64 } });
      content.push({ type: 'text', text: req.json ? `${req.prompt}\n\nAnswer with JSON only.` : req.prompt });
      const body: Json = { model, max_tokens: req.maxTokens ?? 4096, messages: [{ role: 'user', content }] };
      if (req.system) body.system = req.system;
      const r = p.http({
        url: 'https://api.anthropic.com/v1/messages', method: 'post',
        headers: { 'x-api-key': key(), 'anthropic-version': '2023-06-01' }, contentType: 'application/json', body: JSON.stringify(body),
      });
      check('Claude', r.status, r.body);
      const obj = JSON.parse(r.body) as Json;
      const text = ((obj.content as Json[] | undefined) ?? []).filter((x) => x.type === 'text').map((x) => x.text as string).join('');
      if (!text) throw new AppError('Claude returned no text.');
      return text;
    },
  };
}

export function createAi(p: Platform, config: AppConfig): AiClient {
  return config.aiProvider === 'claude' ? createClaude(p, config.claudeModel) : createGemini(p, config.geminiModel);
}

/** The JSON object in an AI answer (tolerates ```json fences and text around it). */
export function extractJson<T = unknown>(text: string): T | null {
  const fenced = text.match(/```(?:json)?\s*([\s\S]*?)```/);
  const candidates = [fenced?.[1], text];
  for (const c of candidates) {
    if (!c) continue;
    const start = c.search(/[[{]/);
    if (start < 0) continue;
    for (let end = c.length; end > start; end--) {
      const ch = c[end - 1];
      if (ch !== '}' && ch !== ']') continue;
      try { return JSON.parse(c.slice(start, end)) as T; } catch { /* try a shorter slice */ }
    }
  }
  return null;
}
