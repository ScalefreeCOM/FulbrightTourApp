import type { Platform } from '../platform';
import { Mapping } from './mapping';

/**
 * Organisation settings (the equivalent of the desktop app's config/studytours.config.json), stored as JSON in the
 * Script Property `config`. Short, non-secret values only. Lookup order, per key: the user's own override
 * (User Property `config.user`), then the Script Property, then the defaults here.
 * The long letter sample text lives in its own Script Property (`config.letterSampleText`) because one property
 * value is limited to 9 KB. Shared secrets are separate properties (see `Secrets`).
 */
export interface AppConfig {
  /** Salesforce My Domain URL, e.g. https://example.my.salesforce.com */
  salesforceURL: string;
  /** Consumer key of the Salesforce External Client App (OAuth with PKCE, no secret). */
  salesforceConsumerKey: string;
  /** Shared Google Drive folder that contains one folder per study tour. */
  driveParentFolderId: string;
  /** Google Slides template copied into each tour folder as the agenda. */
  agendaTemplateId: string;
  /** Default knowledge base (Google Doc) for the email assistant. */
  knowledgeBaseURL: string;
  /** Google Chat space of the team ("spaces/…" or its URL). Optional. */
  googleChatSpace: string;
  /** Google Form copied into each tour folder as the attendees' feedback form. Optional. */
  feedbackFormTemplateId: string;
  feedbackConsentKeywords: string[];
  /** Google Doc copied for each invitation letter. Optional. */
  invitationLetterTemplateId: string;
  /** Google Doc copied for both feedback reports. Optional. */
  reportTemplateId: string;
  /** Names, first names or emails of the two default signers of the invitation letters. */
  invitationLetterSigners: string[];
  /** Contact person for scheduling in the letters, as written there. Empty = the sample text's. */
  invitationLetterContact: string;
  /** Salesforce API version. */
  apiVersion: string;
  /** Default country calling code for phone numbers without one. */
  defaultCountryCallingCode: string;
  /** "gemini" or "claude". */
  aiProvider: 'gemini' | 'claude';
  geminiModel: string;
  claudeModel: string;
  /** Guests invited to every calendar entry of the tours. */
  calendarGuests: string[];
  inboxQuery: string;
  importantLabel: string;
  answeredLabel: string;
  /** Maximum number of preview photos sent to the AI in one request. */
  reportPhotoCandidates: number;
}

export const DEFAULT_CONFIG: AppConfig = {
  salesforceURL: '',
  salesforceConsumerKey: '',
  driveParentFolderId: '',
  agendaTemplateId: '',
  knowledgeBaseURL: '',
  googleChatSpace: '',
  feedbackFormTemplateId: '',
  feedbackConsentKeywords: [],
  invitationLetterTemplateId: '',
  reportTemplateId: '',
  invitationLetterSigners: [],
  invitationLetterContact: '',
  apiVersion: 'v62.0',
  defaultCountryCallingCode: '+49',
  aiProvider: 'gemini',
  geminiModel: 'gemini-3.1-pro-preview',
  claudeModel: 'claude-opus-5-5',
  calendarGuests: [],
  inboxQuery: 'in:inbox newer_than:14d',
  importantLabel: 'Study Tour/Important',
  answeredLabel: 'Study Tour/Answered',
  reportPhotoCandidates: 24,
};

export const PROP = {
  config: 'config',
  userConfig: 'config.user',
  letterSampleText: 'config.letterSampleText',
  mapping: 'mapping',
  geminiKey: 'secret.geminiKey',
  claudeKey: 'secret.claudeKey',
  stripeKey: 'secret.stripeKey',
  pandadocKey: 'secret.pandadocKey',
} as const;

/** Largest value a single Script/User Property may hold (Apps Script limit is 9 KB). */
export const MAX_PROPERTY_CHARS = 8500;

function parseObject(text: string | null): Record<string, unknown> {
  if (!text) return {};
  try {
    const v = JSON.parse(text);
    return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
  } catch { return {}; }
}

/** Only keys that exist in the defaults, with the same type; anything else is dropped. */
export function sanitizeConfig(raw: Record<string, unknown>): Partial<AppConfig> {
  const out: Record<string, unknown> = {};
  for (const [k, def] of Object.entries(DEFAULT_CONFIG)) {
    const v = raw[k];
    if (v === undefined) continue;
    if (typeof def === 'string' && typeof v === 'string') out[k] = v.trim();
    else if (typeof def === 'number' && typeof v === 'number' && Number.isFinite(v)) out[k] = v;
    else if (Array.isArray(def) && Array.isArray(v) && v.every((x) => typeof x === 'string')) out[k] = v.map((x) => x.trim()).filter(Boolean);
  }
  if (out.aiProvider !== undefined && out.aiProvider !== 'gemini' && out.aiProvider !== 'claude') delete out.aiProvider;
  return out as Partial<AppConfig>;
}

export function loadConfig(p: Platform): AppConfig {
  return {
    ...DEFAULT_CONFIG,
    ...sanitizeConfig(parseObject(p.scriptProps.get(PROP.config))),
    ...sanitizeConfig(parseObject(p.userProps.get(PROP.userConfig))),
  };
}

export function loadMapping(p: Platform): Mapping {
  const text = p.scriptProps.get(PROP.mapping);
  if (!text) return new Mapping();
  try { return new Mapping(JSON.parse(text)); } catch { return new Mapping(); }
}

export function letterSampleText(p: Platform): string {
  return p.scriptProps.get(PROP.letterSampleText) ?? '';
}

/** What is missing before the app can be used. Empty = ready. */
export function configProblems(c: AppConfig): string[] {
  const out: string[] = [];
  if (!/^https:\/\/[^/\s]+$/.test(c.salesforceURL)) out.push('salesforceURL must be the https:// My Domain URL without a path');
  if (!c.salesforceConsumerKey) out.push('salesforceConsumerKey is missing');
  if (!c.driveParentFolderId) out.push('driveParentFolderId is missing');
  if (!c.agendaTemplateId) out.push('agendaTemplateId is missing');
  if (!/^\+\d{1,4}$/.test(c.defaultCountryCallingCode)) out.push('defaultCountryCallingCode must look like +49');
  return out;
}

/** Google Drive / Docs ids and URLs: the id inside a URL, or the text itself. */
export function googleId(textOrUrl: string): string {
  const t = textOrUrl.trim();
  const m = t.match(/\/d\/([A-Za-z0-9_-]{10,})/) ?? t.match(/\/folders\/([A-Za-z0-9_-]{10,})/) ?? t.match(/[?&]id=([A-Za-z0-9_-]{10,})/);
  return m ? m[1] : t;
}

/** Saves the shared config after validating it. Admin-only at the call site (`isAdmin`). */
export function saveConfig(p: Platform, raw: unknown): { saved: AppConfig; problems: string[] } {
  const clean = sanitizeConfig(typeof raw === 'object' && raw !== null ? (raw as Record<string, unknown>) : {});
  const text = JSON.stringify(clean);
  if (text.length > MAX_PROPERTY_CHARS) throw new Error('The configuration is too large for one Script Property (9 KB). Move long texts to the letter sample text.');
  p.scriptProps.set(PROP.config, text);
  const saved = loadConfig(p);
  return { saved, problems: configProblems(saved) };
}

export function saveLetterSampleText(p: Platform, text: string): void {
  if (text.length > MAX_PROPERTY_CHARS) throw new Error(`The sample text is too long (${text.length} of ${MAX_PROPERTY_CHARS} characters).`);
  p.scriptProps.set(PROP.letterSampleText, text);
}
