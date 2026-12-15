# European Fulbright Study Tours: Google Apps Script web app

A web version of the study tour app for team members on the Google domain. It runs **alongside** the desktop app:
Salesforce stays the shared memory, so both apps read and write the same records. Steps that only exist in the desktop
app (host Excel forms, WhatsApp, LinkedIn) show "Do this step in the desktop app" with a `fulbright-tours://` link.

Concept and decisions: [`docs/plans/google-apps-script.md`](../docs/plans/google-apps-script.md).
Developer conventions: [`DEVELOPMENT.md`](DEVELOPMENT.md).

## Set up (once, by an administrator)

1. **Apps Script project.** Create a standalone Apps Script project owned by a shared account. Copy
   `.clasp.example.json` to `.clasp.json` and put the project's script id in it. Then `npm install`, `npx clasp login`.
2. **Google Cloud project** (Project settings → Google Cloud Platform project): link a Cloud project in which the
   Google Chat API (team chat) is enabled. Without it, only the team chat stops working.
3. **Deploy:** `npm run deploy`. The web app runs "as the user accessing the web app" and is limited to the
   Google domain (see `appsscript.json`). First visit: every member authorizes the Google scopes once.
4. **Salesforce External Client App:** add the web app's address (`https://script.google.com/macros/s/<deployment>/exec`,
   shown in Settings) as a **callback URL**. Scopes `api` and `refresh_token`, PKCE on, as for the desktop app.
   Redeploy in place (*Deploy → Manage deployments → Edit*) so the address does not change.
5. **First administrator:** in the Apps Script editor run `installFirstAdmin` once (or set the Script Property
   `admins` to a comma-separated list of emails).
6. **Organisation settings:** open the web app → Settings. Enter the values from the desktop app's
   `config/studytours.config.json` (Salesforce URL and consumer key, Drive folder, templates) and the shared AI keys.
   Short values are stored as one JSON Script Property (`config`); keys as separate properties; the letter sample
   text in `config.letterSampleText`.
7. **Each member:** open the web app → Settings → *Connect Salesforce* (their own Salesforce user).

Script Properties can be read by everyone who can edit the script: keep the editor list short.

## Limits worth knowing

- One execution may run 6 minutes; long jobs are chunked.
- `UrlFetchApp` quota: about 20,000 calls a day (consumer) or 100,000 (Workspace).
- Member data is never written to properties, caches, sheets or logs.
