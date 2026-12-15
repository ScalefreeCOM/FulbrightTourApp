# Plan: Google Apps Script web app, running alongside the Mac app

Status: concept, not started. Based on the state of the repository on 2026-12-15 (README, `Package.swift`,
`GoogleClient.swift`, `SalesforceClient.swift`, `AppConfig.swift`). Effort and feasibility statements are estimates.

## Goal

A web version of the Study Tours app that lives in Google Workspace, so team members on the Google domain can use it
without installing the Mac app. It runs **alongside** the Mac app; members without access to the Google domain keep
using the Mac app.

## Decisions

- **Runs alongside the Mac app.** Salesforce stays the shared memory; both apps read and write the same records.
  Neither app is a copy of the other's data.
- **Web app UI** (`HtmlService`), not a Sheets-based workflow.
- **Domain users** use the web app, deployed as "execute as user accessing the web app" with access limited by the
  Salesforce user table (see below). Everyone else uses the Mac app.
- **The Google Workspace is the Fulbright one (`fulbrightmail.org`)**, not any other organisation's: the Apps Script
  project, its Google Cloud project and the shared Drive content are created and owned by `fulbrightmail.org`
  accounts. GitHub is unaffected.
- **Access** is open to any Google account at the deployment level, but the app only lets in people who are active
  users in the Salesforce user table with the same email address as their Google account (checked after the
  Salesforce sign-in); everyone else sees only a sign-in screen.
- **Out of scope** (stay Mac-only): the hosts' Excel (XLSX) registration forms, the WhatsApp integration itself
  (reading WhatsApp's local database), **all LinkedIn support** (posts, pictures, captions from posts), the web
  remote control and the iPad app.
- **Report photos arrive through Drive, prepared by the Mac app.** The Mac app stores the WhatsApp photos
  (`<program> – WhatsApp photos`) in the tour's Drive folder, as it does today, and **also creates a reduced preview
  of every one of them** (see [Photos for the reports](#photos-for-the-reports)). The Apps Script version only reads
  that folder. It has no WhatsApp code, no image resizing, and the AI selects from the previews later. The web app
  does not use LinkedIn at all: the `<program> – LinkedIn photos` folder is ignored, and reports made in the web app
  use WhatsApp photos only. (Reports made in the Mac app still prefer LinkedIn pictures.)

## What carries over and what does not

| Area | In Apps Script |
|---|---|
| Gmail, Drive, Docs, Slides, Calendar, Forms | Simpler than today. `GmailApp`, `DriveApp`, `DocumentApp`, `SlidesApp`, `CalendarApp` and `FormApp` run as the signed-in user. The Google OAuth layer in `GoogleClient.swift` (PKCE, loopback receiver, refresh tokens) is not needed. |
| Salesforce | Port of `SalesforceClient` with `UrlFetchApp` and the `apps-script-oauth2` library. The External Client App needs a second callback URL, `https://script.google.com/macros/d/<id>/usercallback`. Tokens go in User Properties, so each member keeps their own Salesforce user. |
| Config and mapping | See [Configuration](#configuration). |
| Secrets | Keychain is replaced by `PropertiesService`; the encrypted team key file is not needed. |
| UI | SwiftUI is replaced by an `HtmlService` web app calling `google.script.run`. |
| Web remote control, iPad app | Not needed; the web app replaces both. |
| AI (Gemini, Claude) | Plain `UrlFetchApp` calls. No streaming, so Bill's chat becomes request/response. |
| Report photos | Read from the Drive folders the Mac app fills. The reduced previews are created by the Mac app (Apps Script has no image resizing); the web app sends them to the AI and inserts the chosen originals into the Doc as blobs (`appendImage`), so the Mac app's copy-share-delete workaround is not needed. |

## Hard limits that shape the design

- **6 minutes per execution.** Long jobs (loading and cleansing about 70 members, bulk write-back to Salesforce,
  inbox scan, report drafting) must be chunked, or resumed through time-driven triggers with a saved cursor.
- **UrlFetch quotas** (roughly 20k calls per day on consumer accounts, 100k on Workspace). Use Salesforce composite
  and batch calls and SOQL with relationship fields.
- **No Swift reuse.** This is a rewrite in TypeScript (V8). The logic in `StudyToursCore` is the specification, not
  the source.
- **Passport and ID data.** The app promises that member data lives in memory only. In Apps Script this means: no
  `CacheService`, no Sheets, and no member data in `Logger` or execution logs.
- **Per-user state.** Web app deployment uses "execute as user accessing the web app", limited by the Salesforce user table (see Access above).

## Working alongside the Mac app

1. **Both apps must write identical data.** Cleansing results, phone formats, the "data shared with …" records and
   the passport-deletion audit Task must come out the same from either app.
   - `config/salesforce-mapping.default.json` stays the single shared contract.
   - Shared **test fixtures** (input member records and the expected cleansed output) run in both `swift test` and
     Vitest, so the two implementations cannot drift.
2. **No data lives in the web app.** All state is in Salesforce (checklist, invitation letter state, signers).
   The only exception is per-user preferences in User Properties.
3. **Desktop-only steps are visible.** Where a step is only available in the desktop app (host Excel forms), the
   web app shows a "Do this step in the desktop app" note on that card instead of a dead end, with an
   **Open desktop app** link (see [Opening the desktop app from the web app](#opening-the-desktop-app-from-the-web-app)).
4. **The Drive folders are a second shared contract.** The report photos depend on the Mac app's naming and
   layout, described in [Photos for the reports](#photos-for-the-reports). The web app must parse the same names;
   the fixtures cover the name parsing and the candidate selection. The web app must not create, rename or delete
   photos or previews; only the Mac app writes there.
5. **Concurrent use of the same program.** Salesforce is last-write-wins, as today. The web app reloads before each
   write-back step (the cleansing review) so it does not overwrite a teammate's edits made in the Mac app.

## Photos for the reports

The report feature picks photos with the AI. Today the Mac app does this in one step at report time (it downloads
the candidates from Drive and shrinks them with `ReportPhotos.preview`, longest side 768 px). Apps Script cannot
resize images, so for the web app the Mac app prepares the previews **ahead of time, for all photos**, and the AI
selects later.

**What the Mac app does (new work in the Swift app):**

1. **Keeps the WhatsApp photo folder in Drive** (already the case): `<program> – WhatsApp photos`, synced every 15
   minutes while the app runs.
2. **Creates a preview for every photo, as soon as it is stored.** A JPEG, longest side 768 px (same as today), in a
   sub-folder `previews` of the photo folder, with the **same file name as the original**. Created once per photo
   (matched by name); a missing preview is created on the next sync, so older tours are filled in too.
   LinkedIn pictures are not touched by this change.

**What the web app does:**

1. Lists the `previews` sub-folder of the WhatsApp photos and reads the date from the file name
   (`yyyy-MM-dd HH.mm.ss …`, as `ReportPhotos.date(fromName:)` does).
2. Chooses the candidates and sends their previews to the AI in one request. Creating previews for *all* photos does
   not remove the need for a cap on the **request**: keep the Mac app's selection (up to 24, preferably tour days,
   spread over time) as the default and make the number configurable, because request size and the 6-minute limit
   still apply.
3. Takes the AI's choice (3 to 5 photos with captions), fetches **only those originals** by the preview's file name
   from the parent folder, and inserts them into the report Doc.

**Shared contract** (covered by the shared fixtures): the folder name, the `previews` sub-folder, the same-name
rule and the file-name timestamp.

**Edge cases:** no `previews` folder yet means the report is created without photos, and the status line says so; a
preview without its original is skipped; the report card shows the arrival time of the newest photo so the team sees
a stale sync.

## Opening the desktop app from the web app

The "Do this step in the desktop app" note carries an **Open desktop app** link that opens the Mac app on the matching
screen and program.

**Status:** `main` has no way to be opened from a link (no `CFBundleURLTypes`, no `onOpenURL`). The change below is
implemented on the branch `feature/url-scheme` (not merged yet; the iPad part is untested because XcodeGen is not
installed on the development machine):

- Register the custom URL scheme `fulbright-tours://` (decided) in the Mac app's `Info.plist` (written by
  `scripts/build-app.sh`) **and in the iPad app** (`iPad/project.yml`, under the target's Info `CFBundleURLTypes`).
  Both apps share the SwiftUI code, so one `.onOpenURL` handler serves both.
- Handle it in `StudyToursApp.swift` with `.onOpenURL`, for example
  `fulbright-tours://open?screen=phase4&program=<Salesforce id>`.
- Reuse what exists: the web remote control's `showOnMac` action already maps a screen name to a sidebar item
  (`RemoteControl.screen(_:)`) and brings the app to the front. The URL handler should call the same code, so both
  entry points stay consistent. It selects a screen and, if given, a program; it never starts work or sends data.
- Only the program id and a screen name travel in the link. No member data, no tokens.

Behavior and limits in the web app:

- The browser asks once whether it may open the app. If the desktop app is not installed, nothing happens, so the
  link is shown with a short hint ("Not installed? Use the desktop app from <download/location>"); there is no
  reliable way to detect that from a web page.
- The link works on a Mac or iPad where the app is installed (Safari on iPad asks before opening it), and not on a
  phone. If both apps are on one iPad-class device, the OS picks the app that registered the scheme. The web app
  cannot tell which device the member is on, so the same link is shown everywhere.
- On the iPad, host Excel forms do not exist either, so for that step the link opens the matching screen but the
  step itself still needs the Mac. The note should say "on a Mac" for this step.
- Until the URL scheme exists, the note still shows, but without the link.

This is a separate small task in the Swift app; it should be done before Phase 3 so the notes can ship with the link.

## Architecture

```
gas/
  appsscript.json        # scopes, webapp: USER_ACCESSING + ANYONE (gated by access.ts)
  src/core/              # pure TS, ported from StudyToursCore (no GAS globals, unit-testable)
  src/services/          # salesforce.ts, google.ts, ai.ts (thin wrappers over UrlFetchApp / GAS services)
  src/server/            # doGet, functions for google.script.run, triggers
  src/ui/                # web app front end
  test/                  # Vitest, with fixtures shared with the Swift tests
  package.json           # clasp + esbuild (bundle to one file; GAS has no modules)
```

`core/` stays free of GAS globals, so cleansing, E.164 phone handling, ID-validity checks, mapping and the
invitation-letter logic run under Vitest like the Swift tests do today. The existing cases in
`Tests/StudyToursCoreTests` are ported alongside.

## Configuration

The Mac app's config (`AppConfig.swift`) has short non-secret values (URLs, Drive/template IDs, lists) and one long
text (`invitationLetterSampleText`), plus secrets and the field mapping.

| Data | Where | Why |
|---|---|---|
| Org config (IDs, URLs, lists) | **Script Properties**, one JSON string under a single key, e.g. `config` | Shared by all members; not exposed to web app users. |
| Long text (letter sample text) | **Hidden `Config` sheet**, or a Google Doc referenced by ID | A Script Property value is capped at 9 KB (500 KB for all properties). |
| Field mapping | **Bundled in the code**, built from `salesforce-mapping.default.json`; optional override in Script Properties | Versioned with the code; the field check compares against it. |
| Secrets (Claude/Gemini/Stripe/PandaDoc keys, Salesforce tokens) | **User Properties**, per person | Private to the person's Google account; no organisation-wide keys. Replaces the team key file. |
| Per-user state (Salesforce tokens, chosen program, personal overrides) | **User Properties** | Isolated per Google account, like the per-member Keychain items today. |

**Lookup order:** User Properties override, then Script Properties, then defaults bundled in the code.

**Filling it in:** a one-time, admin-only Settings page writes the JSON through `PropertiesService` and validates it
before saving (for example, the Drive folder ID is reachable and the Salesforce URL is HTTPS). Initial values are
imported once from `config/studytours.config.json`.

**Caveat:** Script Properties are visible to everyone who can edit the script, so they are not a true secret store.
Keep the editor list short. The alternative is Google Secret Manager via `UrlFetchApp`, at the cost of a Cloud
project dependency.

## Phases

**Phase 0: Decisions and setup**
- Changes needed in the Mac app first (small, separate tasks in the Swift code):
  1. The URL scheme for the **Open desktop app** link.
  2. Previews for all WhatsApp report photos in a `previews` sub-folder (see
     [Photos for the reports](#photos-for-the-reports)).
- Create the standalone script, the Google Cloud project (needed for the Chat advanced service) and the new
  Salesforce External Client App callback.
- Test the Salesforce sign-in against a sandbox before building anything else.

**Phase 1: Skeleton and auth**
- clasp and esbuild, `appsscript.json` scopes (taken from `GoogleClient.scopes`), Salesforce OAuth with PKCE,
  config loader, admin-only Settings page, field check (port of `schemaReport`).
- *Done when:* a domain user signs in, sees their Salesforce user and gets the field check result.

**Phase 2: Core and Salesforce client**
- Port the models, mapping, field catalog, `SalesforceClient`, `Cleansing`, the ID-validity rules and the
  invitation-letter logic.
- Create the shared fixtures with the Swift tests.
- *Done when:* the Vitest suite is green against the shared fixtures and a live read of a program works.

**Phase 3: Web app, core workflow**
1. Setup: program, tour folder, agenda template copy, checklist Tasks.
2. Host outreach and invitation letters (Docs template copy with `{{placeholders}}`).
3. Registration and data quality: load, cleanse, review, write back (chunked for the 6-minute limit).
4. Attendance list and the passport-data deletion with its audit Task.

**Phase 4: Remaining workflow**
- Agenda slides and calendar sync.
- Feedback form creation, and the two report drafts (publication and internal), including photos, as described in
  [Photos for the reports](#photos-for-the-reports): read the previews the Mac app prepared (WhatsApp photos
  only), let the AI pick 3 to 5 with captions (same rules as the Mac app; port the prompt and rules from
  `ReportPhotos.swift` / `ReportDocument.swift`), and insert the chosen originals into the *Impressions from the
  tour* section. Without previews, the reports are created without photos.
- Inbox scan as a time-driven trigger with a resumable cursor.
- Host Excel forms: **desktop-only**; the web app shows "Do this step in the desktop app" with an **Open desktop app**
  link to the matching screen.

**Phase 5: Optional**
- Bill assistant (non-streaming), team chat (Chat advanced service), Stripe and PandaDoc.
- Not included: the WhatsApp integration (Mac-only; its photos reach the web app through Drive, see
  [Photos for the reports](#photos-for-the-reports)) and **LinkedIn** (no LinkedIn client, posts, pictures or
  captions in the web app).

**Phase 6: Hardening and rollout**
- Test a realistic program of about 70 members against quotas and timeouts.
- Audit the logs for personal data.
- Pilot with the team on one real tour, running both apps against the same program.
- Add a README section: setup, scopes, limits, and which phases are Mac-only.

## Proposed v1 scope

Phases 0 to 3 plus the wrap-up deletion: setup, host outreach and invitation letters, registration and data
quality, attendance list, and the passport-data deletion. Phase 4 items follow as capacity allows.

## Risks

1. **Behavior drift between the two apps.** Both write to the same Salesforce data. Mitigation: shared fixtures,
   and strict parity tests for the deletion and audit logic.
2. **The 6-minute limit** on member loading and cleansing. Design for chunked, resumable runs from the start.
3. **Salesforce OAuth through a script.google.com callback.** Needs the Phase 0 sandbox test.
4. **The web app depends on the Mac app having synced the photos and created the previews.** If no one runs the
   sync (the Mac app syncs every 15 minutes while it is open), the report has no or stale photos. The report card
   should show when the newest photo in the folder arrived, so the team sees it.
5. **Photo handling and privacy.** The photos show people. Previews go to the AI provider, as in the Mac app; the
   originals are inserted only into the report Doc. Keep the same rule: check that the people shown agree before
   publishing. Do not log file names or content.
6. **Two codebases to maintain.** Mitigation: the Swift app stays the reference; the mapping JSON and fixtures are shared.

## Open questions

- Who owns and deploys the Apps Script project (a shared Google account or an individual)?
- Decided: keys are personal (User Properties), not shared. Secret Manager only if an audit trail or rotation is needed later.
- Which Phase 4 and 5 items are wanted in the first release?
