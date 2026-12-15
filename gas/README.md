# European Fulbright Study Tours: Google Apps Script web app

A web version of the study tour app for team members on the Google domain. It runs **alongside** the desktop app:
Salesforce stays the shared memory, so both apps read and write the same records. Steps that only exist in the desktop
app (host Excel forms, WhatsApp, LinkedIn) show "Do this step in the desktop app" with a `fulbright-tours://` link.

Concept and decisions: [`docs/plans/google-apps-script.md`](../docs/plans/google-apps-script.md).
Developer conventions: [`DEVELOPMENT.md`](DEVELOPMENT.md).

## Who can use it

The web app belongs to the **Fulbright Google Workspace (`fulbrightmail.org`)**: the Apps Script project, its Google
Cloud project, the shared Drive folder, the templates, the calendar and the Chat space all live there, and the script
must be created and owned by a `fulbrightmail.org` account. Do not sign `clasp` in with an account of another domain.
GitHub (this repository) is separate and unchanged.

The deployment is open to **any Google account** (`"access": "ANYONE"`, run as the accessing user), and the app decides
who gets in (`src/server/access.ts`):

- A person gets data only after signing in to Salesforce, and only if the Salesforce user they signed in as is **active
  and has the same email address as their Google account** (checked against the Salesforce user table, `User.Email`).
  Otherwise the Salesforce connection is dropped again.
- Until then the page shows only a sign-in button. Every request except the sign-in ones is refused on the server.
- Administrators (Script Property `admins`) can also open Settings before they have signed in to Salesforce.
- Someone who is deactivated in Salesforce loses access when their saved Salesforce sign-in next fails to refresh.

## Set up (once, by an administrator)

1. **Apps Script project.** Signed in with a **`fulbrightmail.org`** account, create a standalone Apps Script
   project (a shared team account of that domain is best, so the project does not depend on one person). Copy
   `.clasp.example.json` to `.clasp.json` and put the project's script id in it. Then `npm install` and
   `npx clasp login` (again with the `fulbrightmail.org` account).
2. **Google Cloud project** (Project settings → Google Cloud Platform project): link a Cloud project **of the
   `fulbrightmail.org` organisation** in which the Google Chat API (team chat) is enabled. Without it, only the team
   chat stops working.
3. **Deploy:** `npm run deploy`. The web app runs "as the user accessing the web app" and is limited to the
   Google domain (see `appsscript.json`). First visit: every member authorizes the Google scopes once.
4. **Salesforce External Client App:** add the web app's address (`https://script.google.com/macros/s/<deployment>/exec`,
   shown in Settings) as a **callback URL**. Scopes `api` and `refresh_token`, PKCE on, as for the desktop app.
   Redeploy in place (*Deploy → Manage deployments → Edit*) so the address does not change.
5. **First administrator:** in the Apps Script editor run `installFirstAdmin` once (or set the Script Property
   `admins` to a comma-separated list of emails).
6. **Organisation settings:** open the web app → Settings. Enter the values from the desktop app's
   `config/studytours.config.json` (Salesforce URL and consumer key, Drive folder, templates). These organisation
   settings are stored as one JSON Script Property (`config`), the letter sample text in `config.letterSampleText`.
7. **Each member:** open the web app → Settings → *Connect Salesforce* (their own Salesforce user), and add their own
   API keys under *My API keys* (Gemini or Claude for the AI features; Stripe and PandaDoc only for Bill's tools).

**Secrets are personal.** Salesforce tokens and API keys live in the person's own *User Properties*, which only that
Google account's requests can read (`src/core/keys.ts`). There are no organisation-wide API keys, and a key placed in a
Script Property is ignored. Script Properties hold only the organisation settings above (not secrets as such, but still
readable by everyone who can edit the script: keep the editor list short). Keys are write-only in the page.

## Limits worth knowing

- One execution may run 6 minutes; long jobs are chunked.
- `UrlFetchApp` quota: about 20,000 calls a day (consumer) or 100,000 (Workspace).
- Member data is never written to properties, caches, sheets or logs.

## Status and known limits

Phases 0 to 5 of [the plan](../docs/plans/google-apps-script.md) are implemented and covered by unit tests against a
fake platform (`npm test`). **Nothing has been run against real services yet**: no deployed Apps Script, no Salesforce
sandbox sign-in, no real Google, Claude, Gemini, Stripe or PandaDoc calls, and the screens have not been opened in a
browser. Expect request-shape fixes during the first real run; start with the sandbox checklist in the plan (Phase 0).

Not in the web app (use the desktop app, the pages show an "Open desktop app" link): hosts' Excel forms, ask-by-email for
missing data, sending letters for signature (PandaDoc), follow-up campaigns, creating missing Salesforce fields,
Salesforce lead conversion, logging mail as Tasks, LinkedIn and WhatsApp.

Cleansing is shared with the desktop app through `test-fixtures/cleansing.json`, which both test suites read
(`gas/test/cleansing.test.ts` and `Tests/StudyToursCoreTests/CleansingFixtureTests.swift`).

Bill: the read-only switch and the approval cards are enforced in the page. The server checks scope and the plan hash,
but a caller of the handler can switch read-only off. A caller can only do what their own Salesforce, Stripe and
PandaDoc access allows. Conversations live only in the page and are never stored on the server.

The invitation-letter and addressee rules were ported from the committed desktop code; later desktop changes
(for example addressees by role) need to be mirrored in `src/core/invitationLetter.ts`.
