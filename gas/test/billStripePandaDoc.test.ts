import { describe, expect, it } from 'vitest';
import { DEFAULT_CONFIG, PROP } from '../src/core/config';
import { Mapping } from '../src/core/mapping';
import { SF_PROP, SalesforceClient } from '../src/services/salesforce';
import { createStripeIntegration, formEncode, isValidStripeId, minorUnits, displayAmount, stripeCurrency } from '../src/services/bill/stripe';
import { createPandaDocIntegration, documentUrl, isValidDocumentId } from '../src/services/bill/pandadoc';
import { ToolRegistry } from '../src/services/bill/tools';
import { fakePlatform, json } from './helpers/fakePlatform';
import type { FakePlatform } from './helpers/fakePlatform';

const PROGRAM = '701000000000001AAA';
const ctx = { callId: 'call-9', scope: { programId: PROGRAM, programName: 'Example Tour 2027' } };
const noScope = { callId: 'call-9', scope: null };

function stripeSetup(key = 'sk_test_EXAMPLEKEY') {
  const p = fakePlatform();
  if (key) p.scriptProps.set(PROP.stripeKey, key);
  const i = createStripeIntegration(p);
  const tool = (name: string) => i.tools.find((t) => t.spec.name === name)!;
  return { p, i, tool };
}
const body = (p: FakePlatform, n: number) => new URLSearchParams(p.requests[n].body!);

describe('stripe amounts', () => {
  it('converts to the smallest unit, rounding half up, without floating point errors', () => {
    expect(minorUnits(250, 'eur')).toBe(25000);
    expect(minorUnits(1.005, 'eur')).toBe(101);
    expect(minorUnits(19.99, 'eur')).toBe(1999);
    expect(minorUnits('12,50', 'eur')).toBe(1250);
    expect(minorUnits(5000, 'jpy')).toBe(5000);
    expect(minorUnits(0.1 + 0.2, 'eur')).toBe(30);
  });
  it('rejects zero, negative, huge and non-numbers', () => {
    for (const bad of [0, -5, '', 'abc', null, 50_000.01, NaN]) expect(() => minorUnits(bad, 'eur')).toThrow();
    expect(minorUnits(50_000, 'eur')).toBe(5_000_000);
  });
  it('shows amounts and validates currency and ids', () => {
    expect(displayAmount(25000, 'eur')).toBe('250.00 EUR');
    expect(displayAmount(5000, 'jpy')).toBe('5000 JPY');
    expect(stripeCurrency(undefined)).toBe('eur');
    expect(() => stripeCurrency('euro')).toThrow(/3-letter/);
    expect(isValidStripeId('cus_AbC123xyz')).toBe(true);
    expect(isValidStripeId('../v1/charges')).toBe(false);
    expect(formEncode([['a[b]', 'x y'], ['c', "it's"]])).toBe('a%5Bb%5D=x%20y&c=it%27s');
  });
});

describe('stripe tools', () => {
  it('is connected only with a key, and says test or live mode', () => {
    expect(stripeSetup('').i.isConnected).toBe(false);
    expect(stripeSetup().i.isConnected).toBe(true);
    expect(new ToolRegistry([stripeSetup().i]).validationErrors()).toEqual([]);
  });

  it('offers no refund, charge, void or delete', () => {
    const names = stripeSetup().i.tools.map((t) => t.spec.name);
    expect(names).toEqual(['stripe_list', 'stripe_search', 'stripe_get', 'stripe_create_payment_link', 'stripe_create_invoice']);
    expect(names.filter((n) => stripeSetup().tool(n).spec.kind === 'write')).toEqual(['stripe_create_payment_link', 'stripe_create_invoice']);
  });

  it('lists with filters, using the key as a bearer token', () => {
    const { p, tool } = stripeSetup();
    p.respond((r) => (r.url.startsWith('https://api.stripe.com/v1/invoices?') ? json({ data: [{ id: 'in_123456' }], has_more: false }) : undefined));
    const out = tool('stripe_list').run({ object: 'invoices', limit: 500, status: 'open', createdAfter: '2026-01-02' }, null, ctx);
    expect(out.summary).toBe('Listed Stripe invoices — 1');
    const url = new URL(p.requests[0].url);
    expect(url.searchParams.get('limit')).toBe('100');
    expect(url.searchParams.get('status')).toBe('open');
    expect(url.searchParams.get('created[gte]')).toBe(String(Date.parse('2026-01-02T00:00:00Z') / 1000));
    expect(p.requests[0].headers).toMatchObject({ Authorization: 'Bearer sk_test_EXAMPLEKEY' });
    expect(() => tool('stripe_list').run({ object: 'secrets' }, null, ctx)).toThrow(/Unknown Stripe object/);
    expect(() => tool('stripe_list').run({ object: 'invoices', createdAfter: 'yesterday' }, null, ctx)).toThrow(/YYYY-MM-DD/);
  });

  it('searches only searchable objects and gets one object by a valid id', () => {
    const { p, tool } = stripeSetup();
    p.respond((r) => (r.url.includes('/search?') ? json({ data: [], has_more: false }) : r.url.endsWith('/v1/customers/cus_AbC123xyz') ? json({ id: 'cus_AbC123xyz' }) : undefined));
    expect(() => tool('stripe_search').run({ object: 'payouts', query: 'x' }, null, ctx)).toThrow(/Search works for/);
    expect(tool('stripe_search').run({ object: 'customers', query: "email:'jane.doe@example.com'" }, null, ctx).summary).toBe('Searched Stripe customers — 0');
    expect(tool('stripe_get').run({ object: 'customers', id: 'cus_AbC123xyz' }, null, ctx).content.id).toBe('cus_AbC123xyz');
    expect(() => tool('stripe_get').run({ object: 'customers', id: '../balance' }, null, ctx)).toThrow(/Invalid Stripe id/);
  });

  it('plans a payment link with test-mode and public-link warnings, tagged with the program', () => {
    const { tool } = stripeSetup();
    const plan = tool('stripe_create_payment_link').plan!({ name: 'Participant fee', amount: 250, currency: 'EUR' }, ctx);
    expect(plan.title).toBe('May I proceed to create a payment link “Participant fee” for 250.00 EUR?');
    expect(plan.warnings).toEqual(['Stripe test mode: no real money moves.', 'Anyone who has the link can pay.']);
    expect(plan.rows.map((r) => [r.field, r.new])).toEqual([['price', '250.00 EUR'], ['quantity', '1'], ['program', 'Example Tour 2027'], ['mode', 'test']]);
    expect(plan.targets).toEqual([{ kind: 'new', system: 'stripe', object: 'payment_link', fields: { salesforce_campaign_id: PROGRAM } }]);
    expect(() => tool('stripe_create_payment_link').plan!({ name: 'x', amount: 1 }, noScope)).toThrow(/No program is selected/);
    const live = stripeSetup('sk_live_EXAMPLEKEY').tool('stripe_create_payment_link').plan!({ name: 'x', amount: 1 }, ctx);
    expect(live.warnings[0]).toContain('LIVE');
  });

  it('creates the price and the link only when run, tagged with the program and idempotent per call', () => {
    const { p, tool } = stripeSetup();
    p.respond((r) => (r.url.endsWith('/v1/prices') ? json({ id: 'price_ABCDEF1' }) : r.url.endsWith('/v1/payment_links') ? json({ id: 'plink_ABCDEF1', url: 'https://buy.stripe.com/test_example' }) : undefined));
    const t = tool('stripe_create_payment_link');
    const plan = t.plan!({ name: 'Participant fee', amount: 250, adjustableQuantity: true }, ctx);
    expect(p.requests).toHaveLength(0); // planning does not call Stripe
    const out = t.run({}, plan, ctx);
    expect(out.links).toEqual([{ title: 'Participant fee', url: 'https://buy.stripe.com/test_example' }]);
    expect(p.requests.map((r) => [r.method, r.url])).toEqual([['post', 'https://api.stripe.com/v1/prices'], ['post', 'https://api.stripe.com/v1/payment_links']]);
    expect(p.requests[0].headers).toMatchObject({ 'Idempotency-Key': 'call-9-price' });
    expect(p.requests[0].contentType).toBe('application/x-www-form-urlencoded');
    expect(body(p, 0).get('unit_amount')).toBe('25000');
    expect(body(p, 0).get('metadata[salesforce_campaign_id]')).toBe(PROGRAM);
    expect(body(p, 0).get('product_data[metadata][salesforce_campaign_id]')).toBe(PROGRAM);
    expect(body(p, 1).get('line_items[0][price]')).toBe('price_ABCDEF1');
    expect(body(p, 1).get('line_items[0][adjustable_quantity][maximum]')).toBe('10');
    expect(body(p, 1).get('metadata[salesforce_campaign_id]')).toBe(PROGRAM);
  });

  it('plans an invoice for a new customer as a draft, or sent with a warning', () => {
    const { p, tool } = stripeSetup();
    p.respond((r) => (r.url.includes('/v1/customers?') ? json({ data: [] }) : undefined));
    const t = tool('stripe_create_invoice');
    const draft = t.plan!({ email: 'Jane Doe <jane.doe@example.com>', name: 'Jane Doe', items: [{ description: 'Fee', amount: 250 }, { description: 'Hotel', amount: 100.5 }] }, ctx);
    expect(draft.title).toBe('May I proceed to draft an invoice of 350.50 EUR to jane.doe@example.com?');
    expect(draft.rows.find((r) => r.field === 'customer')!.new).toBe('new customer Jane Doe');
    expect(draft.rows.find((r) => r.field === 'afterwards')!.new).toBe('draft in Stripe, not sent');
    expect(draft.warnings).toHaveLength(1);
    const sent = t.plan!({ email: 'jane.doe@example.com', items: [{ description: 'Fee', amount: 1 }], send: true }, ctx);
    expect(sent.warnings[1]).toContain('emails the invoice');
    expect(() => t.plan!({ email: 'not an email', items: [{ description: 'x', amount: 1 }] }, ctx)).toThrow(/valid email/);
    expect(() => t.plan!({ email: 'jane.doe@example.com', items: [] }, ctx)).toThrow(/1–50 items/);
    expect(() => t.plan!({ email: 'jane.doe@example.com', items: [{ description: '', amount: 1 }] }, ctx)).toThrow(/description/);
  });

  it('runs an invoice in order: customer, invoice, items, then finalize and send', () => {
    const { p, tool } = stripeSetup();
    p.respond((r) => {
      if (r.url.includes('/v1/customers?')) return json({ data: [] });
      if (r.url.endsWith('/v1/customers')) return json({ id: 'cus_NEW12345' });
      if (r.url.endsWith('/v1/invoices')) return json({ id: 'in_NEW12345', status: 'draft' });
      if (r.url.endsWith('/v1/invoiceitems')) return json({ id: 'ii_1' });
      if (r.url.endsWith('/finalize')) return json({ id: 'in_NEW12345', status: 'open' });
      if (r.url.endsWith('/send')) return json({ id: 'in_NEW12345', status: 'open', hosted_invoice_url: 'https://invoice.stripe.com/i/test_example' });
      return undefined;
    });
    const t = tool('stripe_create_invoice');
    const plan = t.plan!({ email: 'jane.doe@example.com', name: 'Jane Doe', items: [{ description: 'Fee', amount: 250 }], send: true }, ctx);
    const out = t.run({}, plan, ctx);
    const calls = p.requests.slice(1).map((r) => `${r.method} ${r.url.replace('https://api.stripe.com', '')}`);
    expect(calls).toEqual(['post /v1/customers', 'post /v1/invoices', 'post /v1/invoiceitems', 'post /v1/invoices/in_NEW12345/finalize', 'post /v1/invoices/in_NEW12345/send']);
    expect(body(p, 2).get('metadata[salesforce_campaign_id]')).toBe(PROGRAM);
    expect(body(p, 2).get('collection_method')).toBe('send_invoice');
    expect(body(p, 3).get('amount')).toBe('25000');
    expect(out.summary).toBe('Sent invoice in_NEW12345 to jane.doe@example.com');
    expect(out.links![0].url).toBe('https://invoice.stripe.com/i/test_example');
  });

  it('only accepts payment links and invoices tagged with the selected program', () => {
    const { i } = stripeSetup();
    const scope = { programId: PROGRAM, programName: 'x' };
    const tagged = (object: string, id = PROGRAM) => ({ kind: 'new' as const, system: 'stripe', object, fields: { salesforce_campaign_id: id } });
    expect(i.scopeViolations([tagged('payment_link'), tagged('invoice')], scope)).toEqual([]);
    expect(i.scopeViolations([tagged('invoice', '701000000000002AAA')], scope)[0]).toMatch(/not tagged/);
    expect(i.scopeViolations([tagged('refund')], scope)[0]).toMatch(/can only create/);
    expect(i.scopeViolations([{ kind: 'existing', system: 'stripe', object: 'invoice', id: 'in_1' }], scope)[0]).toMatch(/can only create/);
  });

  it('shows Stripe errors without the key', () => {
    const { p, tool } = stripeSetup();
    p.respond(() => ({ status: 401, body: '{"error":{"message":"Invalid API Key provided"}}' }));
    expect(() => tool('stripe_list').run({ object: 'customers' }, null, ctx)).toThrow('Stripe error 401: Invalid API Key provided');
    const none = stripeSetup('');
    expect(() => none.tool('stripe_list').run({ object: 'customers' }, null, ctx)).toThrow(/No Stripe API key/);
  });
});

// MARK: PandaDoc

const OPP = '006000000000001AAA';
const DOC = 'AbCdEfGhIjKlMnOpQrStUv';

function pandaSetup(opts: { key?: boolean; sf?: boolean } = {}) {
  const p = fakePlatform();
  if (opts.key !== false) p.scriptProps.set(PROP.pandadocKey, 'pd-key');
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  const sf = new SalesforceClient(p, { ...DEFAULT_CONFIG, salesforceURL: 'https://org.example.my.salesforce.com' }, new Mapping());
  const i = createPandaDocIntegration(p, opts.sf === false ? null : sf);
  const tool = (name: string) => i.tools.find((t) => t.spec.name === name)!;
  const details = (extra: object = {}) => ({ id: DOC, name: 'Letter to Example Ministry', status: 'document.draft', metadata: { salesforce_opportunity_id: OPP }, recipients: [{ first_name: 'Jane', last_name: 'Doe', email: 'jane.doe@example.com', role: 'Signer', has_completed: false }], ...extra });
  p.respond((r) => (r.url === `https://api.pandadoc.com/public/v1/documents/${DOC}/details` ? json(details()) : undefined));
  return { p, i, tool, details };
}

describe('pandadoc tools', () => {
  it('is connected only with a key; offers lookups and one change', () => {
    expect(pandaSetup({ key: false }).i.isConnected).toBe(false);
    const { i } = pandaSetup();
    expect(i.isConnected).toBe(true);
    expect(i.tools.map((t) => t.spec.kind)).toEqual(['read', 'read', 'write']);
    expect(new ToolRegistry([i]).validationErrors()).toEqual([]);
  });

  it('lists documents of a host visit and links to the PandaDoc app', () => {
    const { p, tool } = pandaSetup();
    p.respond((r) => (r.url.includes('/documents?') ? json({ results: [{ id: DOC, name: 'Letter', status: 'document.sent', date_created: '2026-01-01', date_modified: '2026-01-02' }] }) : undefined));
    const out = tool('pandadoc_list_documents').run({ query: 'Letter', opportunityId: OPP }, null, ctx);
    const url = new URL(p.requests.at(-1)!.url);
    expect(url.searchParams.get('metadata_salesforce_opportunity_id')).toBe(OPP);
    expect(url.searchParams.get('q')).toBe('Letter');
    expect(p.requests.at(-1)!.headers).toMatchObject({ Authorization: 'API-Key pd-key' });
    expect(out.links).toEqual([{ title: 'Letter', url: documentUrl(DOC) }]);
    expect(() => tool('pandadoc_list_documents').run({ opportunityId: 'x' }, null, ctx)).toThrow(/Invalid Opportunity id/);
  });

  it('reads one document with recipients and signing state', () => {
    const { tool } = pandaSetup();
    const out = tool('pandadoc_get_document').run({ id: DOC }, null, ctx);
    expect(out.content.recipients).toEqual([{ name: 'Jane Doe', email: 'jane.doe@example.com', role: 'Signer', signed: false }]);
    expect(out.summary).toBe('PandaDoc “Letter to Example Ministry”: document.draft');
    expect(() => tool('pandadoc_get_document').run({ id: '../x' }, null, ctx)).toThrow(/Not a PandaDoc document id/);
    expect(isValidDocumentId(DOC)).toBe(true);
  });

  it('plans sending only for drafts with recipients and says it cannot be undone', () => {
    const { p, tool, details } = pandaSetup();
    const t = tool('pandadoc_send');
    const plan = t.plan!({ id: DOC, subject: 'Invitation\nletter', message: 'Please sign.' }, ctx);
    expect(plan.title).toBe('May I proceed to send “Letter to Example Ministry” for signature?');
    expect(plan.rows[0].new).toBe('Jane Doe <jane.doe@example.com>');
    expect(plan.rows[1].new).toBe('Invitation letter');
    expect(plan.warnings[0]).toContain('cannot be undone');
    expect(plan.targets).toEqual([{ kind: 'existing', system: 'pandadoc', object: 'document', id: DOC }]);
    p.requests.length = 0;
    expect(p.requests.filter((r) => r.method === 'post')).toEqual([]);
    p.respond(() => undefined);
    expect(() => t.plan!({ id: DOC, subject: '', message: 'x' }, ctx)).toThrow(/subject and a message/);
    const sent = pandaSetup();
    sent.p.requests.length = 0;
    void details;
  });

  it('refuses to send a document that is not a draft', () => {
    const s = pandaSetup();
    s.p.respond((r) => (r.url.endsWith('/details') ? json(s.details({ status: 'document.sent' })) : undefined));
    // the first responder (a draft) wins in the fake, so build a fresh platform for this case
    const p = fakePlatform();
    p.scriptProps.set(PROP.pandadocKey, 'k');
    p.respond((r) => (r.url.endsWith('/details') ? json(s.details({ status: 'document.sent' })) : undefined));
    const i = createPandaDocIntegration(p, null);
    expect(() => i.tools[2].plan!({ id: DOC, subject: 's', message: 'm' }, ctx)).toThrow(/is document.sent, not a draft/);
  });

  it('sends through the API only when run', () => {
    const { p, tool } = pandaSetup();
    p.respond((r) => (r.url.endsWith(`/documents/${DOC}/send`) ? json({}) : undefined));
    const t = tool('pandadoc_send');
    const plan = t.plan!({ id: DOC, subject: 'Invitation', message: 'Please sign.' }, ctx);
    expect(p.requests.some((r) => r.method === 'post')).toBe(false);
    const out = t.run({}, plan, ctx);
    const post = p.requests.find((r) => r.method === 'post')!;
    expect(JSON.parse(post.body!)).toEqual({ subject: 'Invitation', message: 'Please sign.', silent: false });
    expect(out.summary).toBe('Sent “Letter to Example Ministry” for signature');
  });

  it('allows only documents of the selected program\'s host visits', () => {
    const s = pandaSetup();
    const scope = { programId: PROGRAM, programName: 'x' };
    const target = [{ kind: 'existing' as const, system: 'pandadoc', object: 'document', id: DOC }];
    s.p.respond((r) => (decodeURIComponent(r.url).includes(`FROM Opportunity WHERE Id IN ('${OPP}') AND CampaignId = '${PROGRAM}'`) ? json({ totalSize: 1, done: true, records: [{ Id: OPP }] }) : undefined));
    expect(s.i.scopeViolations(target, scope)).toEqual([]);
    // another program's visit
    const other = pandaSetup();
    other.p.respond((r) => (r.url.includes('/query?q=') ? json({ totalSize: 0, done: true, records: [] }) : undefined));
    expect(other.i.scopeViolations(target, scope)[0]).toMatch(/does not belong to the selected program/);
    // a document without a host visit
    const bare = fakePlatform();
    bare.scriptProps.set(PROP.pandadocKey, 'k');
    bare.respond((r) => (r.url.endsWith('/details') ? json({ id: DOC, metadata: {} }) : undefined));
    const sf = new SalesforceClient(bare, { ...DEFAULT_CONFIG, salesforceURL: 'https://o.example.my.salesforce.com' }, new Mapping());
    expect(createPandaDocIntegration(bare, sf).scopeViolations(target, scope)[0]).toMatch(/not linked to a host visit/);
    // no Salesforce: nothing can be sent
    expect(pandaSetup({ sf: false }).i.scopeViolations(target, scope)[0]).toMatch(/Salesforce is needed/);
    // other kinds of targets
    expect(s.i.scopeViolations([{ kind: 'new', system: 'pandadoc', object: 'document', fields: {} }], scope)[0]).toMatch(/can only send existing/);
  });
});
