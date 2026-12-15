import { PROP, configProblems, loadConfig, saveConfig, saveLetterSampleText, letterSampleText, MAX_PROPERTY_CHARS } from '../core/config';
import { AppError } from '../platform';
import { need } from './registry';
import { isVerified } from './access';
import type { HandlerMap } from './registry';
import { Mapping } from '../core/mapping';

const SECRETS: Record<string, string> = { gemini: PROP.geminiKey, claude: PROP.claudeKey, stripe: PROP.stripeKey, pandadoc: PROP.pandadocKey };

function requireAdmin(isAdmin: boolean): void {
  if (!isAdmin) throw new AppError('Only administrators can change the organisation settings. (Script Property "admins" lists them.)');
}

/** Connection state, configuration and sign-in: what the page needs before anything else. */
export const coreApi: HandlerMap = {
  /** The first call of the page. */
  getState: (ctx) => {
    const authorized = isVerified(ctx.platform, ctx.sf, ctx.userEmail);
    // Anyone with a Google account can open the page; only verified people (and administrators) get more than the sign-in screen.
    if (!authorized && !ctx.isAdmin) {
      return { user: ctx.userEmail, authorized: false, isAdmin: false, configProblems: [], salesforce: { connected: false, instanceURL: '', redirectURI: '' },
        ai: { provider: '', configured: false, name: '' }, secrets: {}, desktopLinkScheme: 'fulbright-tours' };
    }
    return {
      user: ctx.userEmail,
      authorized,
      isAdmin: ctx.isAdmin,
      configProblems: configProblems(ctx.config),
      salesforce: { connected: ctx.sf.isConnected, instanceURL: ctx.sf.instanceURL, redirectURI: ctx.sf.redirectURI },
      ai: { provider: ctx.config.aiProvider, configured: ctx.ai.isConfigured, name: ctx.ai.name },
      secrets: Object.fromEntries(Object.entries(SECRETS).map(([k, prop]) => [k, ctx.platform.scriptProps.get(prop) !== null])),
      desktopLinkScheme: 'fulbright-tours',
    };
  },

  salesforceConnectUrl: (ctx) => ({ url: ctx.sf.authorizeUrl() }),

  salesforceDisconnect: (ctx) => { ctx.sf.disconnect(); return { connected: false }; },

  /** Everything the Settings form shows. No secret values, ever. */
  getSettings: (ctx) => {
    requireAdmin(ctx.isAdmin);
    return {
      config: loadConfig(ctx.platform),
      letterSampleText: letterSampleText(ctx.platform),
      mappingOverride: ctx.platform.scriptProps.get(PROP.mapping) ?? '',
      maxPropertyChars: MAX_PROPERTY_CHARS,
    };
  },

  saveSettings: (ctx, args) => {
    requireAdmin(ctx.isAdmin);
    const result = saveConfig(ctx.platform, args?.config);
    if (typeof args?.letterSampleText === 'string') saveLetterSampleText(ctx.platform, args.letterSampleText);
    return { config: result.saved, problems: result.problems };
  },

  /** Empty text removes the override. Must be JSON of the same shape as config/salesforce-mapping.default.json. */
  saveMappingOverride: (ctx, args) => {
    requireAdmin(ctx.isAdmin);
    const text = typeof args?.text === 'string' ? args.text.trim() : '';
    if (text === '') { ctx.platform.scriptProps.remove(PROP.mapping); return { saved: false }; }
    if (text.length > MAX_PROPERTY_CHARS) throw new AppError('The mapping override is too large for one Script Property (9 KB).');
    let parsed: unknown;
    try { parsed = JSON.parse(text); } catch { throw new AppError('The mapping override is not valid JSON.'); }
    new Mapping(parsed);
    ctx.platform.scriptProps.set(PROP.mapping, text);
    return { saved: true };
  },

  /** Shared API keys. Write-only: the value is never sent back. */
  saveSecret: (ctx, args) => {
    requireAdmin(ctx.isAdmin);
    const name = need(args, 'name');
    const prop = SECRETS[name];
    if (!prop) throw new AppError('Unknown secret.');
    const value = typeof args.value === 'string' ? args.value.trim() : '';
    if (value === '') ctx.platform.scriptProps.remove(prop); else ctx.platform.scriptProps.set(prop, value);
    return { name, set: value !== '' };
  },
};
