import type { Platform } from '../platform';
import { PROP } from './config';

/**
 * API keys are personal. Each person keeps their own in their own User Properties, which are private to their Google
 * account; there are no organisation-wide keys and a key in a Script Property is never used. Services ask for the
 * Script Property name of a key (PROP.claudeKey …); `withPersonalKeys` answers from the person's User Properties.
 */
export const KEY_NAMES = ['gemini', 'claude', 'stripe', 'pandadoc'] as const;
export type KeyName = (typeof KEY_NAMES)[number];

const KEY_PROP_NAME: Record<KeyName, string> = { gemini: PROP.geminiKey, claude: PROP.claudeKey, stripe: PROP.stripeKey, pandadoc: PROP.pandadocKey };
export const USER_KEY_PROP: Record<KeyName, string> = { gemini: 'key.gemini', claude: 'key.claude', stripe: 'key.stripe', pandadoc: 'key.pandadoc' };
export const MAX_KEY_CHARS = 500;

const nameOf = (prop: string): KeyName | undefined => KEY_NAMES.find((n) => KEY_PROP_NAME[n] === prop);

/** A view of the platform where the key properties come from the person's own User Properties and nowhere else. */
export function withPersonalKeys(p: Platform): Platform {
  const shared = p.scriptProps;
  return Object.create(p, {
    scriptProps: {
      value: {
        get: (k: string): string | null => { const n = nameOf(k); return n ? p.userProps.get(USER_KEY_PROP[n]) : shared.get(k); },
        set: (k: string, v: string): void => shared.set(k, v),
        remove: (k: string): void => shared.remove(k),
        keys: (): string[] => shared.keys(),
      },
    },
  }) as Platform;
}
