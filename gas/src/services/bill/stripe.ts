import { AppError, HttpError, readableError } from '../../platform';
import type { Platform } from '../../platform';
import { PROP } from '../../core/config';
import type { ActionPlan, ChangeRow, Json } from '../../core/bill/types';
import { approvalTitle } from '../../core/bill/persona';
import { STRIPE_NOTES, STRIPE_OBJECTS, STRIPE_PROGRAM_KEY, STRIPE_PROGRAM_NAME_KEY, STRIPE_SEARCHABLE, specsFor } from '../../core/bill/toolSpecs';
import type { AssistantTool, Integration, ToolCtx } from './tools';

/**
 * Bill's Stripe tools: look up anything (customers, payments, invoices, links ...); create payment links and invoices for
 * the selected program (read-only switch, approval card, tagged with the program). No refunds, charges, voids or
 * deletions. The key is the shared Script Property `secret.stripeKey`. Mirrors Logic/StripeIntegration.swift and
 * Services/StripeClient.swift.
 */

const BASE = 'https://api.stripe.com';
const MAX_ITEM_AMOUNT = 50_000;
const MAX_ITEMS = 50;
const ZERO_DECIMAL = new Set(['bif', 'clp', 'djf', 'gnf', 'jpy', 'kmf', 'krw', 'mga', 'pyg', 'rwf', 'ugx', 'vnd', 'vuv', 'xaf', 'xof', 'xpf']);

export type FormPairs = [string, string][];

const enc = (s: string) => encodeURIComponent(s).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
export const formEncode = (pairs: FormPairs): string => pairs.map(([k, v]) => `${enc(k)}=${enc(v)}`).join('&');

export class StripeApi {
  constructor(private p: Platform) {}
  private get key(): string { return this.p.scriptProps.get(PROP.stripeKey) ?? ''; }
  get isConfigured(): boolean { return this.key !== ''; }
  /** Test keys (`sk_test_…`, `rk_test_…`) only touch test data. */
  get isTestMode(): boolean { return this.key.includes('_test_'); }

  private call(method: 'get' | 'post', path: string, query: FormPairs, form: FormPairs, idempotencyKey?: string): Json {
    if (!this.key) throw new AppError('No Stripe API key is set up for you (Settings → My API keys).');
    const headers: Record<string, string> = { Authorization: `Bearer ${this.key}` };
    if (idempotencyKey) headers['Idempotency-Key'] = idempotencyKey;
    const url = BASE + path + (query.length ? '?' + formEncode(query) : '');
    const r = this.p.http({ url, method, headers, ...(method === 'post' ? { contentType: 'application/x-www-form-urlencoded', body: formEncode(form) } : {}) });
    if (r.status >= 400) throw new HttpError('Stripe', r.status, readableError(r.body));
    return JSON.parse(r.body);
  }
  get(path: string, query: FormPairs = []): Json { return this.call('get', path, query, []); }
  post(path: string, form: FormPairs, idempotencyKey?: string): Json { return this.call('post', path, [], form, idempotencyKey); }
}

// MARK: Helpers

export const isValidStripeId = (s: string): boolean => /^[a-z]{2,8}_[A-Za-z0-9_]{6,}$/.test(s);

export function stripePath(object?: string): string {
  const p = object ? STRIPE_OBJECTS[object] : undefined;
  if (!p) throw new AppError(`Unknown Stripe object. Use one of: ${Object.keys(STRIPE_OBJECTS).sort().join(', ')}.`);
  return p;
}

export function stripeCurrency(v: unknown): string {
  const c = (typeof v === 'string' && v.trim() ? v.trim() : 'eur').toLowerCase();
  if (!/^[a-z]{3}$/.test(c)) throw new AppError('Currency must be a 3-letter code such as EUR.');
  return c;
}

/** Amount in normal units -> Stripe's smallest unit, rounded half up, without floating-point surprises. */
export function minorUnits(v: unknown, currency: string): number {
  let raw: string;
  if (typeof v === 'number') raw = Number.isFinite(v) ? v.toFixed(8).replace(/0+$/, '').replace(/\.$/, '') : '';
  else if (typeof v === 'string') raw = v.trim().replace(',', '.');
  else throw new AppError('Give an amount.');
  const m = raw.match(/^(\d+)(?:\.(\d+))?$/);
  if (!m || Number(raw) <= 0) throw new AppError('Amounts must be positive numbers.');
  if (Number(raw) > MAX_ITEM_AMOUNT) throw new AppError(`Amounts above ${MAX_ITEM_AMOUNT} per item are not accepted; use the Stripe dashboard.`);
  const digits = ZERO_DECIMAL.has(currency) ? 0 : 2;
  const frac = (m[2] ?? '').padEnd(digits + 1, '0');
  let n = Number(m[1] + frac.slice(0, digits)); // capped by MAX_ITEM_AMOUNT, so exact
  if (Number(frac[digits] ?? '0') >= 5) n += 1;
  return n;
}

export function displayAmount(minor: number, currency: string): string {
  const zero = ZERO_DECIMAL.has(currency);
  const major = zero ? String(minor) : (minor / 100).toFixed(2);
  return `${major} ${currency.toUpperCase()}`;
}

export const stripeDashboard = (path: string, test: boolean): string => `https://dashboard.stripe.com${test ? '/test' : ''}/${path}`;

const programMetadata = (programId: string, programName: string, prefix = 'metadata'): FormPairs => [
  [`${prefix}[${STRIPE_PROGRAM_KEY}]`, programId], [`${prefix}[${STRIPE_PROGRAM_NAME_KEY}]`, programName.slice(0, 450)],
];

const emailOf = (s: string): string => (s.match(/<([^>]+)>/)?.[1] ?? s).trim();
const isEmail = (s: string): boolean => /^[^\s@<>,;"'()[\]]+@[^\s@<>,;"'()[\]]+\.[A-Za-z]{2,}$/.test(s);
const limitOf = (v: unknown): string => String(Math.min(Math.max(Math.trunc(Number(v) || 20), 1), 100));

// MARK: Integration

export function createStripeIntegration(p: Platform): Integration {
  const api = new StripeApi(p);
  const spec = (name: string) => specsFor('stripe').find((s) => s.name === name)!;
  const modeWarning = () => (api.isTestMode ? 'Stripe test mode: no real money moves.' : 'Stripe LIVE mode: this involves real money.');

  const listTool: AssistantTool = {
    spec: spec('stripe_list'),
    run(args) {
      const object = String(args.object ?? '');
      const path = stripePath(object);
      const q: FormPairs = [['limit', limitOf(args.limit)]];
      if (typeof args.customer === 'string' && args.customer) {
        if (!isValidStripeId(args.customer)) throw new AppError('Invalid customer id.');
        q.push(['customer', args.customer]);
      }
      if (typeof args.email === 'string' && args.email) q.push(['email', args.email]);
      if (typeof args.status === 'string' && args.status) q.push(['status', args.status]);
      if (typeof args.createdAfter === 'string' && args.createdAfter) {
        const t = /^\d{4}-\d{2}-\d{2}$/.test(args.createdAfter) ? Date.parse(args.createdAfter + 'T00:00:00Z') : NaN;
        if (Number.isNaN(t)) throw new AppError('createdAfter must be YYYY-MM-DD.');
        q.push(['created[gte]', String(Math.floor(t / 1000))]);
      }
      const r = api.get(path, q);
      const data = (r.data as Json[]) ?? [];
      return { content: { data, has_more: r.has_more ?? false }, summary: `Listed Stripe ${object} — ${data.length}` };
    },
  };

  const searchTool: AssistantTool = {
    spec: spec('stripe_search'),
    run(args) {
      const object = String(args.object ?? '');
      if (!STRIPE_SEARCHABLE.includes(object)) throw new AppError(`Search works for: ${[...STRIPE_SEARCHABLE].sort().join(', ')}. Use stripe_list for others.`);
      const query = String(args.query ?? '').trim();
      if (!query) throw new AppError('Give a search query.');
      const r = api.get(stripePath(object) + '/search', [['query', query], ['limit', limitOf(args.limit)]]);
      const data = (r.data as Json[]) ?? [];
      return { content: { data, has_more: r.has_more ?? false }, summary: `Searched Stripe ${object} — ${data.length}` };
    },
  };

  const getTool: AssistantTool = {
    spec: spec('stripe_get'),
    run(args) {
      const id = String(args.id ?? '');
      if (!isValidStripeId(id)) throw new AppError('Invalid Stripe id.');
      const r = api.get(stripePath(String(args.object ?? '')) + '/' + id);
      return { content: r, summary: `Stripe ${args.object} ${id}` };
    },
  };

  const paymentLinkTool: AssistantTool = {
    spec: spec('stripe_create_payment_link'),
    plan(args, tc: ToolCtx): ActionPlan {
      const scope = tc.scope;
      if (!scope) throw new AppError('No program is selected.');
      const name = String(args.name ?? '').trim();
      if (!name || name.length > 250) throw new AppError('Give a name of at most 250 characters.');
      const currency = stripeCurrency(args.currency);
      const amount = minorUnits(args.amount, currency);
      const adjustable = args.adjustableQuantity === true;
      const mode = api.isTestMode ? 'test' : 'live';
      const row = (field: string, value: string): ChangeRow => ({ object: 'Payment link', record: name, field, new: value });
      return {
        title: approvalTitle(`create a payment link “${name}” for ${displayAmount(amount, currency)}`),
        rows: [row('price', displayAmount(amount, currency)), row('quantity', adjustable ? 'payer chooses (1–10)' : '1'), row('program', scope.programName), row('mode', mode)],
        warnings: [modeWarning(), 'Anyone who has the link can pay.'],
        targets: [{ kind: 'new', system: 'stripe', object: 'payment_link', fields: { [STRIPE_PROGRAM_KEY]: scope.programId } }],
        payload: { name, amount, currency, adjustable, programId: scope.programId, programName: scope.programName, idempotency: tc.callId },
      };
    },
    run(_args, plan) {
      const pl = plan!.payload;
      const key: string = pl.idempotency;
      const price = api.post('/v1/prices', [
        ['currency', pl.currency], ['unit_amount', String(pl.amount)], ['product_data[name]', pl.name],
        ...programMetadata(pl.programId, pl.programName, 'product_data[metadata]'), ...programMetadata(pl.programId, pl.programName),
      ], key + '-price');
      if (typeof price.id !== 'string') throw new AppError('Stripe did not return a price.');
      const form: FormPairs = [['line_items[0][price]', price.id], ['line_items[0][quantity]', '1']];
      if (pl.adjustable) form.push(['line_items[0][adjustable_quantity][enabled]', 'true'], ['line_items[0][adjustable_quantity][minimum]', '1'], ['line_items[0][adjustable_quantity][maximum]', '10']);
      const link = api.post('/v1/payment_links', [...form, ...programMetadata(pl.programId, pl.programName)], key + '-link');
      const url: string = link.url ?? '';
      return { content: { id: link.id ?? null, url, price: price.id }, summary: `Created payment link “${pl.name}”`, links: url ? [{ title: pl.name, url }] : [] };
    },
  };

  const invoiceTool: AssistantTool = {
    spec: spec('stripe_create_invoice'),
    plan(args, tc: ToolCtx): ActionPlan {
      const scope = tc.scope;
      if (!scope) throw new AppError('No program is selected.');
      const email = emailOf(String(args.email ?? ''));
      if (!isEmail(email)) throw new AppError('Not a valid email address.');
      const currency = stripeCurrency(args.currency);
      const raw = (args.items as Json[]) ?? [];
      if (!raw.length || raw.length > MAX_ITEMS) throw new AppError(`Give 1–${MAX_ITEMS} items.`);
      const items = raw.map((i) => {
        const d = String(i?.description ?? '').trim();
        if (!d) throw new AppError('Every item needs a description.');
        return { description: d.slice(0, 500), amount: minorUnits(i?.amount, currency) };
      });
      const days = Math.min(Math.max(Math.trunc(Number(args.daysUntilDue) || 14), 1), 365);
      const send = args.send === true;
      const existing = ((api.get('/v1/customers', [['email', email], ['limit', '1']]).data as Json[]) ?? [])[0];
      const name: string = existing?.name ?? String(args.name ?? '').trim();
      const total = items.reduce((s, i) => s + i.amount, 0);
      const row = (field: string, value: string): ChangeRow => ({ object: 'Invoice', record: email, field, new: value });
      const rows: ChangeRow[] = [
        row('customer', existing ? `${name} (${existing.id})` : `new customer ${name || email}`),
        ...items.map((i) => row(i.description, displayAmount(i.amount, currency))),
        row('total', displayAmount(total, currency)), row('due', `${days} days after sending`), row('program', scope.programName),
        row('afterwards', send ? `finalized and emailed to ${email}` : 'draft in Stripe, not sent'),
      ];
      const warnings = [modeWarning()];
      if (send) warnings.push(`Stripe emails the invoice to ${email} at once; a sent invoice can only be voided in the Stripe dashboard.`);
      return {
        title: approvalTitle(`${send ? 'send' : 'draft'} an invoice of ${displayAmount(total, currency)} to ${email}`),
        rows, warnings,
        targets: [{ kind: 'new', system: 'stripe', object: 'invoice', fields: { [STRIPE_PROGRAM_KEY]: scope.programId } }],
        payload: { email, name, customerId: existing?.id ?? null, items, currency, days, send, programId: scope.programId, programName: scope.programName, idempotency: tc.callId },
      };
    },
    run(_args, plan) {
      const pl = plan!.payload;
      const key: string = pl.idempotency;
      let customer: string = pl.customerId ?? '';
      if (!customer) {
        const form: FormPairs = [['email', pl.email]];
        if (pl.name) form.push(['name', pl.name]);
        customer = api.post('/v1/customers', [...form, ...programMetadata(pl.programId, pl.programName)], key + '-customer').id ?? '';
        if (!customer) throw new AppError('Stripe did not return the customer.');
      }
      const invoice = api.post('/v1/invoices', [
        ['customer', customer], ['collection_method', 'send_invoice'], ['days_until_due', String(pl.days)], ['currency', pl.currency],
        ['pending_invoice_items_behavior', 'exclude'], ...programMetadata(pl.programId, pl.programName),
      ], key + '-invoice');
      if (typeof invoice.id !== 'string') throw new AppError('Stripe did not return the invoice.');
      (pl.items as { description: string; amount: number }[]).forEach((item, i) => {
        api.post('/v1/invoiceitems', [
          ['customer', customer], ['invoice', invoice.id], ['currency', pl.currency], ['amount', String(item.amount)], ['description', item.description],
          ...programMetadata(pl.programId, pl.programName),
        ], `${key}-item-${i}`);
      });
      let final = invoice;
      if (pl.send) {
        api.post(`/v1/invoices/${invoice.id}/finalize`, [], key + '-finalize');
        final = api.post(`/v1/invoices/${invoice.id}/send`, [], key + '-send');
      }
      const url: string | undefined = final.hosted_invoice_url ?? undefined;
      return {
        content: { id: invoice.id, status: final.status ?? null, hosted_invoice_url: url ?? null, customer },
        summary: pl.send ? `Sent invoice ${invoice.id} to ${pl.email}` : `Drafted invoice ${invoice.id} for ${pl.email}`,
        links: [{ title: `Invoice ${invoice.id}`, url: url ?? stripeDashboard(`invoices/${invoice.id}`, api.isTestMode) }],
      };
    },
  };

  return {
    id: 'stripe', displayName: 'Stripe',
    get isConnected() { return api.isConfigured; },
    systemNotes: STRIPE_NOTES,
    tools: [listTool, searchTool, getTool, paymentLinkTool, invoiceTool],
    /** Bill only creates objects, each tagged with the selected program. */
    scopeViolations(targets, scope) {
      return targets.flatMap((t) => {
        const label = t.kind === 'existing' ? `${t.object} ${t.id}` : `new ${t.object}`;
        if (t.kind !== 'new' || t.system !== 'stripe' || !['payment_link', 'invoice'].includes(t.object)) return [`${label}: Bill can only create Stripe payment links and invoices`];
        return t.fields[STRIPE_PROGRAM_KEY] === scope.programId ? [] : [`${label}: not tagged with the selected program`];
      });
    },
  };
}
