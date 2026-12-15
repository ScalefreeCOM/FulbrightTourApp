import type { HttpRequest, HttpResponse, KeyValueStore, Platform } from '../../src/platform';

export function memoryStore(initial: Record<string, string> = {}): KeyValueStore {
  const m = new Map(Object.entries(initial));
  return {
    get: (k) => (m.has(k) ? m.get(k)! : null),
    set: (k, v) => { m.set(k, v); },
    remove: (k) => { m.delete(k); },
    keys: () => [...m.keys()],
  };
}

export type Responder = (req: HttpRequest) => Partial<HttpResponse> | undefined;

export interface FakePlatform extends Platform {
  requests: HttpRequest[];
  logs: string[];
  /** Answers are tried in order; the first responder that returns something wins. */
  respond(fn: Responder): void;
  clock: { value: Date };
}

/** JSON helper for responders. */
export function json(body: unknown, status = 200): Partial<HttpResponse> {
  return { status, body: JSON.stringify(body) };
}

export function fakePlatform(opts: { now?: Date; email?: string } = {}): FakePlatform {
  const responders: Responder[] = [];
  const clock = { value: opts.now ?? new Date('2026-06-01T10:00:00Z') };
  let counter = 0;
  const p: FakePlatform = {
    requests: [],
    logs: [],
    clock,
    respond: (fn) => { responders.push(fn); },
    http(req) {
      p.requests.push(req);
      for (const r of responders) {
        const a = r(req);
        if (a) return { status: a.status ?? 200, body: a.body ?? '', headers: a.headers ?? {} };
      }
      return { status: 404, body: `{"error":"no fake response for ${req.method ?? 'get'} ${req.url}"}`, headers: {} };
    },
    httpBase64(req) {
      const r = p.http(req);
      return { status: r.status, base64: r.body, headers: r.headers };
    },
    userProps: memoryStore(),
    scriptProps: memoryStore(),
    googleToken: () => 'google-test-token',
    webAppUrl: () => 'https://script.google.com/macros/s/EXAMPLE_DEPLOYMENT/exec',
    userEmail: () => opts.email ?? 'jane.doe@example.com',
    sha256Base64Url: (s) => `sha(${s})`,
    randomString: (n) => 'r'.repeat(n),
    uuid: () => `uuid-${++counter}`,
    now: () => new Date(clock.value),
    sleep: () => {},
    log: (m) => { p.logs.push(m); },
  };
  return p;
}
