import type { Platform } from '../platform';
import { loadConfig, loadMapping } from '../core/config';
import type { AppConfig } from '../core/config';
import type { Mapping } from '../core/mapping';
import { SalesforceClient } from '../services/salesforce';
import { createAi } from '../services/ai';
import { withPersonalKeys } from '../core/keys';
import type { AiClient } from '../services/ai';

/**
 * What a request handler gets. Built once per `callApi`. Everything is synchronous (Apps Script has no event loop
 * worth waiting for) and member data is never stored here or logged.
 */
export interface Ctx {
  /** Keys are read from the person's own User Properties (see core/keys.ts); everything else is the plain platform. */
  platform: Platform;
  config: AppConfig;
  mapping: Mapping;
  sf: SalesforceClient;
  /** The team's AI (Gemini or Claude, chosen in the configuration). Created on first use. */
  readonly ai: AiClient;
  userEmail: string;
  isAdmin: boolean;
}

/** A handler is one function the web page can call: `api('name', args)` → `handlers.name(ctx, args)`. */
export type Handler = (ctx: Ctx, args: any) => unknown;
export type HandlerMap = Record<string, Handler>;

export function adminEmails(p: Platform): string[] {
  return (p.scriptProps.get('admins') ?? '').split(/[\s,;]+/).map((s) => s.trim().toLowerCase()).filter(Boolean);
}

export function createCtx(rawPlatform: Platform): Ctx {
  const platform = withPersonalKeys(rawPlatform);
  const config = loadConfig(platform);
  const mapping = loadMapping(platform);
  const userEmail = platform.userEmail();
  let ai: AiClient | undefined;
  return {
    platform, config, mapping,
    sf: new SalesforceClient(platform, config, mapping),
    get ai() { return (ai ??= createAi(platform, config)); },
    userEmail,
    isAdmin: adminEmails(platform).includes(userEmail.toLowerCase()),
  };
}

/** Arguments a handler requires; throws a readable error (shown to the user) when something is missing. */
export function need<T = string>(args: any, key: string, kind: 'string' | 'array' | 'object' | 'boolean' | 'number' = 'string'): T {
  const v = args?.[key];
  const ok = kind === 'array' ? Array.isArray(v) : kind === 'object' ? typeof v === 'object' && v !== null && !Array.isArray(v) : typeof v === kind && (kind !== 'string' || v !== '');
  if (!ok) throw new Error(`Missing or invalid argument "${key}"`);
  return v as T;
}
