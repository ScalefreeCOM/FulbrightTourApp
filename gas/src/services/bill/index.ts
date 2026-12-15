import type { Ctx } from '../../server/registry';
import { createSalesforceIntegration } from './salesforce';
import { createGoogleIntegration } from './google';
import { createStripeIntegration, StripeApi } from './stripe';
import { createPandaDocIntegration } from './pandadoc';
import { createWebIntegration } from './web';
import { ToolRegistry } from './tools';
import { formatToday } from '../../core/bill/persona';

/** Bill's integrations, in the order their tools are offered. The order and the list never change during a conversation. */
export function buildRegistry(ctx: Ctx): ToolRegistry {
  const p = ctx.platform;
  return new ToolRegistry([
    createSalesforceIntegration(ctx.sf),
    createGoogleIntegration(p),
    createStripeIntegration(p),
    createPandaDocIntegration(p, ctx.sf.isConnected ? ctx.sf : null),
    createWebIntegration(p, ctx.config, () => formatToday(p.now())),
  ]);
}

/** Which integrations are available, without revealing any key. */
export function integrationStatus(ctx: Ctx): { id: string; name: string; connected: boolean; detail: string }[] {
  const registry = buildRegistry(ctx);
  const detail: Record<string, [string, string]> = {
    salesforce: ['Connected', 'Not connected (Settings → Connect Salesforce)'],
    google: ['Connected (your Google account)', 'Not connected'],
    stripe: ['API key set', 'No API key of yours (Settings → My API keys)'],
    pandadoc: ['API key set', 'No API key of yours (Settings → My API keys)'],
    web: [`Through ${ctx.ai.name}`, `Needs the ${ctx.ai.name} API key (Settings → My API keys)`],
  };
  return registry.integrations.map((i) => ({
    id: i.id, name: i.displayName, connected: i.isConnected,
    detail: (detail[i.id] ?? ['Connected', 'Not connected'])[i.isConnected ? 0 : 1],
  }));
}

export const stripeMode = (ctx: Ctx): 'test' | 'live' | null => {
  const api = new StripeApi(ctx.platform);
  return !api.isConfigured ? null : api.isTestMode ? 'test' : 'live';
};
