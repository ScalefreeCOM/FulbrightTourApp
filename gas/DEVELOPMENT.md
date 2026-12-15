# Development guide: Google Apps Script web app

The web app runs alongside the macOS/iPad app. Salesforce is the shared memory; both apps read and write the same
records. The Swift code in `../Sources/StudyToursCore` is the specification; this is a TypeScript port of the parts
the plan names (`../docs/plans/google-apps-script.md`). Desktop-only (not ported): host Excel forms, the WhatsApp
integration, all LinkedIn support, the web remote control, the iPad app.

## Commands (run in `gas/`)

```bash
npm install
npm run typecheck   # tsc --noEmit
npm test            # vitest, no network, no Apps Script needed
npm run build       # dist/Code.js, dist/index.html, dist/appsscript.json
```

## Conventions

- **Synchronous code.** Apps Script is synchronous; no `async`/`await`/promises on the server.
- **`Platform` (`src/platform.ts`)** is everything the code needs from Apps Script (HTTP, properties, tokens, time).
  Server code takes a `Platform` (usually through `Ctx`) so it can be tested with `test/helpers/fakePlatform.ts`.
  Google services are called through REST with `platform.googleToken()` (see `src/services/drive.ts`) wherever
  possible. Where an Apps Script class is unavoidable (`DocumentApp`, `SlidesApp`, `CalendarApp`, `FormApp`,
  `SpreadsheetApp`, `GmailApp`), hide it behind a small interface that tests can fake, and keep the real
  implementation in a separate file (`gas*.ts`) that is only built, not unit-tested.
- **JSON-safe data only** across `google.script.run` (no `Date`, `Map`, `Set`, classes). Days are `"YYYY-MM-DD"`,
  points in time ISO 8601 (UTC). Types live in `src/core/types.ts`.
- **Handlers.** The page calls `api('name', args)`; the server looks `name` up in `src/server/handlers.ts`, which merges
  the `*Api.ts` files. A handler is `(ctx: Ctx, args) => data`. Throw `AppError('readable text')` for problems the
  user should read; other errors are replaced by a generic message. Handler names must be unique across modules.
- **Views.** `src/ui/views/<id>.ts` registers one screen with `registerView` (see `src/ui/lib.ts`: `h`, `api`, `act`,
  `state`, `table`, `desktopNote`, …). Text goes in through `textContent`/`h()` only, never `innerHTML`.
- **Configuration** is `ctx.config` (`src/core/config.ts`), Salesforce field names come from `ctx.mapping`
  (`ctx.mapping.get('member.birthDate')`), never hard-coded.
- **Privacy.** Member data (especially identity-document data, dates of birth, emergency contacts) lives in memory for the
  duration of a request or on the page. Never in `CacheService`, Properties, Sheets, `console.log`/`platform.log`
  (log operation names and counts only), URLs, or error messages.
- **Tests.** Vitest in `test/`. Port the matching Swift tests from `../Tests/StudyToursCoreTests` where there are
  any. Test data is fake: Jane Doe, `example.com`, ids like `00Q000000000001AAA`. No real people, hosts or addresses.
- **No secrets** in code or tests. API keys and Salesforce tokens are personal (User Properties, `src/core/keys.ts`); Script Properties hold only organisation settings.
- **No branding, domains or addresses of other organisations** anywhere (code, comments, test data, styles). The Google Workspace of
  the web app is the Fulbright one (`fulbrightmail.org`); GitHub stays where it is. Test data uses `example.com`.
- Match the desktop app's behavior and wording where it is user-visible.

## Files and ownership

Each area owns its files; do not edit other areas' files (ask in your report if you need a change). Shared, already
written: `platform.ts`, `core/{types,mapping,config}.ts`, `services/{salesforce,salesforceProgram,drive,ai}.ts`,
`server/{registry,coreApi,handlers,main}.ts`, `ui/{lib,main}.ts`, `ui/views/settings.ts`.
