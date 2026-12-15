import type { HttpRequest, HttpResponse, KeyValueStore, Platform } from './platform';

function store(props: GoogleAppsScript.Properties.Properties): KeyValueStore {
  return {
    get: (k) => props.getProperty(k),
    set: (k, v) => { props.setProperty(k, v); },
    remove: (k) => { props.deleteProperty(k); },
    keys: () => props.getKeys(),
  };
}

/** The real thing, only usable inside Apps Script. */
export function createGasPlatform(): Platform {
  return {
    http(req: HttpRequest): HttpResponse {
      const params: GoogleAppsScript.URL_Fetch.URLFetchRequestOptions = {
        method: req.method ?? 'get',
        headers: req.headers,
        muteHttpExceptions: true,
        followRedirects: true,
      };
      if (req.body !== undefined) params.payload = req.body;
      if (req.contentType) params.contentType = req.contentType;
      const r = UrlFetchApp.fetch(req.url, params);
      return { status: r.getResponseCode(), body: r.getContentText(), headers: r.getHeaders() as Record<string, string> };
    },
    httpBase64(req: HttpRequest) {
      const r = UrlFetchApp.fetch(req.url, { method: req.method ?? 'get', headers: req.headers, muteHttpExceptions: true, followRedirects: true });
      return { status: r.getResponseCode(), base64: Utilities.base64Encode(r.getContent()), headers: r.getHeaders() as Record<string, string> };
    },
    userProps: store(PropertiesService.getUserProperties()),
    scriptProps: store(PropertiesService.getScriptProperties()),
    googleToken: () => ScriptApp.getOAuthToken(),
    webAppUrl: () => ScriptApp.getService().getUrl(),
    userEmail: () => Session.getActiveUser().getEmail(),
    sha256Base64Url(text) {
      const digest = Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, text, Utilities.Charset.UTF_8);
      return Utilities.base64EncodeWebSafe(digest).replace(/=+$/, '');
    },
    randomString(length) {
      const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
      let out = '';
      while (out.length < length) {
        // Utilities.getUuid() is random (v4); two of them give enough bytes for one character each
        const hex = Utilities.getUuid().replace(/-/g, '');
        for (let i = 0; i + 1 < hex.length && out.length < length; i += 2) out += chars[parseInt(hex.slice(i, i + 2), 16) % chars.length];
      }
      return out;
    },
    uuid: () => Utilities.getUuid(),
    now: () => new Date(),
    sleep: (ms) => Utilities.sleep(ms),
    log: (m) => console.log(m),
  };
}
