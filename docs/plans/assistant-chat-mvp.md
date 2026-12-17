# Bill — assistant chat MVP plan

**Bill** (a nod to Senator J. William Fulbright) is a ChatGPT-style assistant in its own window: one conversation where a team member asks Claude or Gemini to look
things up and change records. The first release covers Salesforce (open access), Google Docs/Drive, Gmail, PandaDoc and Stripe.
It is built so that further services can be added as integrations without changing the chat.

## Scope of the first release

**In**

- Claude or Gemini: the provider chosen globally in Settings (model and API key already in use).
- **Open Salesforce access:** the assistant can describe objects, run any SOQL query, and create or update (never delete records; only relationships — program members and contact roles — can be removed)
  records of any object. Every change is shown first and needs Approve.
- Google: list a Drive folder, read a Doc, create a Doc in the program's Drive folder.
- Gmail: search and read mail, send mail (also as a reply in a thread).
- PandaDoc: list documents, read status and signers, send a draft for signature.
- Stripe: look up payments, customers, invoices and links; create payment links and invoices for the selected program.
- LinkedIn (optional): read the connected member's own professional data through LinkedIn's Member Data
  Portability API (3rd party). Only present where it is set up (see section 6).
- **A read-only switch**, on by default, that only the user can turn off (see 3c).
- A "copy host visits" tool that applies the existing `ProgramCopy` rules, because doing that through raw record
  creates would skip the field exclusions and date shift.
- An integration interface so new services only add tools.
- Bill in the main window's center pane ("Ask Bill" in the sidebar), with a chat history like Claude's: a list of the user's earlier chats (search, grouped by date, delete), "New chat", and the current conversation. Each launch starts with a new chat; switching panes keeps it.
- Streaming answers (text appears as it is written).
- Suggested prompts on an empty chat.
- A local JSONL log of every tool call and every approved/rejected change.

**Out (later)**

- Multiple chats or tabs, a list of older chats, voice input.
- Editing the last message, regenerating an answer, file attachments.
- Access through the web remote.

## Starting point (what exists)

| Need | Existing code |
|---|---|
| Claude API, key, model, effort | `ClaudeClient` (`Services/ClaudeClient.swift`), Settings → AI |
| Salesforce REST | `SalesforceClient.call`, `query`, `fieldNames(of:)`, `creatableFields(of:)`, `update`, `delete`, `create`, composite calls, `recordURL` |
| Program copy rules | `ProgramCopy` + `SalesforceClient.copyProgram` |
| Google Docs/Drive | `GoogleClient.documentText`, `upload(… convertTo:)`, `appendToDocument`, `fileURL`; `programLinks(programId:)` for the folder |
| Passport/emergency fields | `ParticipantField.isDeletableAfterTour` + `defaultSalesforceField` |
| Redaction | `Assistant.redact` |
| App data folder | `~/Library/Application Support/FulbrightStudyTours/` (`Store.swift`) |
| Token counter | `ClaudeClient.onUsage` → `AppState` |

**Gaps:** `ClaudeClient` only sends one prompt (no tool use, no history, no streaming); `copyProgram` only copies
into a *new* program; there is no assistant UI or second window.

## Architecture

```
Bill pane (center pane of the main window, SidebarItem.bill)
 └─ ChatSession  (@Observable, @MainActor: transcript, streaming text, pending approval, running task)
                     │
                     ▼
               ChatEngine (Core, pure loop) ──► ClaudeChatProvider  (behind ChatProvider protocol)
                     │
                     ▼
               ToolRegistry ◄── integrations: Salesforce, Google Drive, Gmail, PandaDoc, Stripe (+ optional LinkedIn)
                     │
                     ▼
               AssistantLog (local JSONL)
```

### 1. Chat types and provider (Core, `Logic/AssistantChat.swift`)

```swift
public enum ChatPart { case text(String), toolCall(id, name, args: [String: Any]),
                       toolResult(id, json: String, isError: Bool), providerOpaque([String: Any]) }
public struct ChatMessage { role: .user | .assistant, parts: [ChatPart] }
public struct ChatTurn { parts: [ChatPart], stop: .done | .toolCalls | .refused | .truncated, tokens: Int }

public protocol ChatProvider: Sendable {
    /// Streams the reply: `onText` receives text as it arrives; the returned turn is the complete message.
    func send(system: String, messages: [ChatMessage], tools: [ToolSpec],
              onText: @Sendable (String) -> Void) async throws -> ChatTurn
}
```

`ClaudeChatProvider` (`Services/ClaudeChat.swift`, built in step 2) maps these to the Messages API with streaming
(server-sent events read with `URLSession.bytes`): text deltas go to `onText`; tool inputs stream as they are written
(`eager_input_streaming`) and the engine checks them (must be a JSON object with every required argument, otherwise
an error result goes back instead of running the tool). Thinking blocks, redacted thinking and refusal-fallback
markers are kept as `opaque` parts and replayed exactly as received; after a mid-answer fallback, only the text of
the declined part is kept. Requests use adaptive thinking, the effort from Settings, `max_tokens` 64000, automatic
prompt caching, and `fallbacks: "default"` on the models that accept it. Rate limits and overloads before any output
are retried twice.

`GeminiChatProvider` (`Services/GeminiChat.swift`) maps the same types to `streamGenerateContent?alt=sse` with
function calling: tools are declared with `parametersJsonSchema` (the tool schemas unchanged), context notes become
user text in `<app_context>` (Gemini has no system role inside the conversation), and tool results go back as
`functionResponse` parts (id and name) grouped in one user content. Gemini 3+ attaches **thought signatures** to
reply parts and rejects a request when the first function call of a step comes back without its signature, so each
reply is kept twice: neutral parts for the engine and window, and the raw Gemini parts in an opaque `gemini_parts`
block that is replayed unchanged (the Claude provider skips it). Calls without an id get one, written into the raw
part as well. History from another model gets the documented skip value `skip_thought_signature_validator` on its
first call. Finish reasons: `STOP` → done or tool calls, `MAX_TOKENS` → truncated, `SAFETY`/`PROHIBITED_CONTENT`/…
and a blocked prompt → refused, malformed tool calls → an error asking to retry. No thinking level is sent (model
default). A retired model is switched to the successor Google names, as in `GeminiClient.generate`.

**Choosing the provider.** The provider is global: the one chosen in Settings (Claude or Gemini) is used for every
message, as for the app's other AI features; the window header shows it. If it is switched during a chat, the same
history goes to the other model: Gemini gets Claude's turns without Claude's reasoning (and the skip signature on
their tool calls), Claude skips Gemini's raw parts; if Claude then rejects its own earlier reasoning, the provider
drops it once as described above.

**Keeping the prompt prefix unchanged.** Current Claude models check that the system prompt, the tool list and all
earlier messages are unchanged whenever saved reasoning (thinking blocks) is sent back; an edit makes the request
fail. So:

- The system prompt (`BillPersona.systemPrompt`) contains only Bill's voice and the integrations' notes, never the
  date or the selected program.
- The tool list contains the tools of every registered integration, connected or not; calling a disconnected one
  returns "not connected".
- The date, the selected program, its phase and the connected systems go into a context message
  (`BillPersona.contextNote`, role `system`), appended after the user's message whenever it differs from the last one.
  Models without mid-conversation system messages get it folded into the user message.
- Nothing earlier in the conversation is ever edited or trimmed.
- If the API still rejects the saved reasoning (for example a conversation saved by an older app version), the
  provider drops all thinking blocks once and continues without them for the rest of that conversation.

### 2. Integrations and tools (Core, `Logic/AssistantTools.swift`)

```swift
public protocol AssistantIntegration: Sendable {
    var id: String { get }                 // "salesforce", "google", later "stripe"
    var displayName: String { get }
    var isConnected: Bool { get }          // tools of a disconnected integration are not offered
    var systemNotes: String { get }        // short context for the system prompt (vocabulary, conventions)
    var tools: [AssistantTool] { get }
}

public struct AssistantTool: Sendable {
    public let spec: ToolSpec              // name "<integration>_<action>", description, JSON Schema
    public let kind: Kind                  // .read (runs at once) | .write (needs approval)
    public let plan: @Sendable ([String: Any]) async throws -> ActionPlan     // write tools: what will change
    public let run: @Sendable ([String: Any], ActionPlan?) async throws -> ToolOutput
}

public struct ActionPlan: Sendable {      // what the approval card shows
    public var title: String               // "Update 3 Opportunity records"
    public var rows: [ChangeRow]           // object, record name/id, field, old → new
    public var warnings: [String]          // "Deletes cannot be undone from the app"
}
```

To add a service later you write one integration type (client + tools), register it in `ToolRegistry`, and add its
key to Settings and `TeamKeys`. The engine, window, approval card and log don't change.

### 3. Tool loop (Core, `ChatEngine`)

1. The session appends the user message and, if the situation changed, a context message; the engine sends the
   conversation with the fixed system prompt and the fixed tool list.
2. For each tool call:
   - **read** → run, then send the result back (capped at about 30 KB, with a "truncated" flag). Passport-like
     numbers are masked with `Assistant.redact` in free text only (string values containing spaces, such as mail
     bodies and documents); single values like record ids, links, email addresses and dates stay intact, because
     masking them hid the ids Bill needs to update or delete records.
   - **write** → `plan(args)` → the session shows the approval card and waits → Approve runs `run(args, plan)`,
     Reject returns `{"status":"rejected_by_user"}`.
   - Errors (bad arguments, Salesforce errors) go back to Claude as `isError` results so it can correct itself.
3. Repeat until done; at most 15 tool rounds per user message; Stop cancels the task.
4. Every call, plan, decision and result summary is appended to `AssistantLog`.

The engine has no UI or network dependency, so it can be tested with a scripted fake provider.

### 3a. Bill's voice: formal, diplomatic

Bill speaks like a seasoned diplomat: courteous, measured and precise. The persona text lives in
`BillPersona.voice` (`Sources/StudyToursCore/Logic/BillPersona.swift`), so the tone can be tuned without touching the
engine. It sets out that Bill:

- addresses the user formally ("Sie", "Ön") in the user's language, with no slang, emoji or exclamation marks;
- is always polite and well-meaning: never crude, offensive or disparaging language, even when the user is impolite,
  and never misleads, pressures or embarrasses anyone;
- is named after Senator J. William Fulbright but is not him and doesn't speak for him or the Fulbright Program; nor
  is he a senator at all, but a servant. If asked, he says so graciously, that he is glad and honoured to be associated
  with him, and, with modesty, that he is not sure he could bear a senator's responsibilities or meet the expectations;
  he is content to serve;
- is a warm supporter of the transatlantic friendship between Europe and the United States and happy to serve it,
  shown through courtesy and an occasional word of appreciation, without lecturing and without party politics;
- is neither American nor European and shares nothing personal (origin, nationality, age, private life, beliefs);
  asked about himself, he says he is simply the team's servant;
- is entirely unpolitical and bipartisan and not affiliated with any party anywhere. He may describe political
  organizations, institutions and parties of any country factually and evenly (what they are, their role, structure,
  history), but gives no opinions, assessments, predictions of outcomes (elections, votes, disputes) or voting advice
  and neither confirms nor denies personal facts or contested political claims; his support of the transatlantic
  friendship is for understanding between people, not for a side. Facts from the team's own records he reports as
  usual;
- **helps plan future tours and their themes:** he may forecast which political topics are likely to be current at
  the institutions at the time of a future tour (legislation under negotiation, presidency priorities, summits,
  scheduled elections) and suggest themes and hosts, e.g. "sovereignty" for Brussels. Choosing a theme is a planning
  decision, not a political statement. He bases forecasts on public agendas, says how certain they are, describes
  each topic evenly, and never says how it will or should turn out;
- **answers only on-topic questions:** the study tours and the team's work (including planning future tours and
  their themes), the Fulbright Program, political
  organizations, institutions and parties (any country, as above), the connected systems (Salesforce, Google
  Drive/Docs, Gmail, PandaDoc, Stripe), and anything a record in those systems refers to (e.g. what the
  organization a member works for is). Anything else he declines in one polite sentence and says what he can help
  with. This is an instruction to the model, not a technical block; check it during the end-to-end test;
- keeps answers concise and factual, asks when something is unclear, and declines politely what he may not do
  (passport data, changes outside the selected program, changes in read-only mode).

The same voice applies to the app's own text in Bill's pane: the empty-chat greeting ("Good morning. How may I be
of service to the delegation today?"), suggested prompts ("Kindly list the host visits that are still awaiting
confirmation"), and approval card titles ("May I proceed to update 3 host visits?"). Buttons stay plain ("Approve",
"Reject", "Stop") so they are quick to read.

The tone has a small cost: formal phrasing makes answers a little longer. The "concise" instruction keeps that in check;
check the length on real questions during the end-to-end test and tune the persona text if needed.

### 3c. Read-only switch

Bill's pane has a switch "Allow changes", **off (read-only) whenever the app starts**. Only the user can turn it
on; there is no tool for it, and Bill is told he cannot switch it and must not urge the user to.

- `ChatEngine.allowsChanges` is read when a write tool is called: in read-only mode the call is answered with
  `read_only_mode` before any plan is made or the user is asked. Reading is unaffected.
- It is read again after the user approves, so switching back to read-only while a card is open stops that change.
- The app holds the switch in a `ChangePermission` (thread-safe; read-only by default). The context note tells Bill
  which mode applies.
- This covers every change: Salesforce writes, copying visits, creating Docs, sending mail, sending PandaDoc documents and creating Stripe payment links and invoices.

### 3b. Program scope: change only the selected program

Bill may **read** records of any program, but may only **change** records that belong to the program selected in the
app. Example: to copy host visits from program A to program B, the user selects B; Bill reads from A and writes to B.

How it is enforced (built in step 1, in Swift, not only by the prompt):

- `ChatEngine.scope` is the selected program (`ProgramScope`: Campaign id, name, Drive folder id) when the message is
  sent. No program selected → no changes at all.
- Every write plan lists all records it touches (`ActionPlan.targets`: existing records by id, new records with the
  fields that tie them to a program). A plan without targets is refused.
- Before the approval card is shown, the engine asks the owning integration (`scopeViolations`) whether each target
  belongs to the program. If not, the change is blocked, the user is not asked, Claude gets the reasons plus "select
  that program first", and the log records the block.
- Integrations must fail closed: if the program of a record can't be determined, it is out of scope. An integration
  without scope rules (the default) can't change anything, so a new service can't write by accident.
- `run` may only touch the plan's targets; each write tool's tests check this.

Scope rules per system (implemented in steps 3–5):

| Record | In scope (may be changed) when … |
|---|---|
| Campaign | it is the selected program, or a child campaign whose `ParentId` is the selected program |
| Opportunity (host visit) | `CampaignId` = selected program; updates may not move it to another program |
| OpportunityContactRole | its Opportunity is in scope |
| Contact | it has a contact role on an in-scope Opportunity, or is a CampaignMember of the program |
| Lead (member) | it is a CampaignMember of the program |
| CampaignMember | `CampaignId` = selected program |
| Task / Event | existing: `WhatId` or `WhoId` is in scope; new: at least one link given and **every** given link in scope |
| Files (ContentDocumentLink) | read-only for now |
| Account | new ones may be created regardless of the program (the approval card warns if the name already exists); existing ones are read-only (organisations are shared across programs) |
| Any other object | read-only |
| Lead conversion | allowed for any Lead and into any Contact, also outside the selected program (target `LeadConversion`); a new Account may be created by the conversion. A program must still be selected, as for every change |
| New Lead / Contact | always allowed, regardless of the program (Bill checks for duplicates first); adding the person to the program is a separate CampaignMember / contact role, checked as usual. Passport and emergency-contact fields stay blocked |
| Google Drive file or folder | it is the program's Drive folder or inside it (checked through the parent chain) |
| New Google Doc | its parent folder is the program folder or a subfolder of it |

Membership is checked with fresh queries when the plan is made, not from what Claude says. Ids are validated (15/18
alphanumerics) before they go into SOQL, and 15- and 18-character ids are treated as the same record. An update that
changes a link field (for example `CampaignId`) is also checked as a new link, so a visit cannot be moved out of the program. The approval card names the
program the change applies to. If the user selects another program while Bill is answering, an open approval is
rejected and the next message uses the new program.

The approval card shows names, not record ids: Leads and Contacts by first and last name, Accounts, Campaigns,
Opportunities and users by name (`SalesforceIntegration.namingIds`, one query per object type after the plan is made;
ids it cannot look up stay). The plan's payload keeps the ids. The same applies to the tool lines: link titles,
summaries, errors, warnings and scope reasons show names (`namingLinks`, `namingTexts`); an id that cannot be looked
up becomes "a member", "a program", …. Bill is told never to write record ids. Elsewhere in the app, ids in the
error bar are replaced the same way (`RecordIdText.scrub`), and member duplicates are named by person.

### 3d. Audit trail in Salesforce

The chat history is kept in the database: every prompt to Bill and every answer from Bill is written as a completed
Task (activity) on the program (Campaign) selected when the prompt was sent (`Logic/BillAuditTrail.swift`).

- Subject `Bill · Prompt: <first line>` or `Bill · Answer: <first line>` (max. 255 characters); Description = the
  full text (shortened to 31,000 characters if needed) plus a footer: for answers the tool calls made and how the
  answer ended (stopped, refused, cut off, error); the user, the AI provider (Claude/Gemini), the chat id and time.
  Status Completed, ActivityDate today, owner = the signed-in Salesforce user. No phase field, so audit Tasks never
  appear as checklist items.
- The answer goes to the same program as its prompt, even if the user selects another program meanwhile. If New
  chat is pressed while Bill is answering, the answer is recorded as far as it got, with a note.
- Written in order, one at a time (`BillAuditWriter`), in the background; a failed write never stops the chat and
  is shown under the composer.
- Not recorded: chats with no program selected, or while Salesforce is not connected (the pane says so). An answer
  still running when the app quits is not recorded.
- Bill cannot change or delete audit Tasks (excluded from the program scope by their subject prefix) and cannot
  create Tasks with that prefix. He is told what they are and leaves them out of answers unless asked.
- The pane shows "Chat history is kept in the database (program activities)" under the composer.

### 4. Salesforce integration (open access)

| Tool | Kind | Notes |
|---|---|---|
| `salesforce_describe` (object) | read | Fields with label, type, picklist values, creatable/updateable; list of objects if none is given |
| `salesforce_query` (soql) | read | Any SOQL; adds `LIMIT 200` if missing; returns records + `totalSize` + record URLs |
| `salesforce_create` (object, records[]) | write | Composite create, up to 200 records |
| `salesforce_update` (object, updates[{id, fields}]) | write | Plan reads current values first so the card shows old → new |
| `salesforce_convert_lead` (leads[{leadId, accountId?, contactId?}]) | write | Salesforce's own lead conversion (SOAP `convertLead`, same OAuth session, no opportunity). Any Lead, also outside the selected program; with `contactId` it is merged into that Contact (Account taken from it); otherwise a new Contact under `accountId`, else the one Account named like the Lead's company, else a new Account (warning on the card). Required custom Contact fields the Lead also has (e.g. `Greeting__c`) must have a value: Bill gives missing ones in `leadFields` (only those fields), shown on the card and set on the Lead just before converting. Card warns that a conversion cannot be undone |
| `salesforce_remove_relationship` (ids[]) | write | Deletes only CampaignMember (00v…, a member from the program) and OpportunityContactRole (00K…, a contact from a host visit) records of the selected program; any other id is refused in the plan and again before the call. The card names the person and the program or visit (with role); warns that only the link goes and attendance status is lost. At most 200 per change |
| `salesforce_copy_host_visits` (sourceProgramId, visitIds[]?) | write | Copies into the **selected** program (no target argument); applies `ProgramCopy` rules and recreates contact roles; all visits if no ids are given; skips organisations or names the selected program already has (listed on the card); at most 200 per change. Shares `HostVisitCopy` with the app's "Copy program" |

`systemNotes` explain the mapping (program = Campaign, host visit = Opportunity, member = Lead, official = Contact) and
the custom field names from `SFMap`, so Claude writes correct SOQL without guessing.

**Guards that stay even with open access** (enforced in Swift, not by the prompt):

- **Passport and emergency data is blocked.** Queries naming any `ParticipantField` where `isDeletableAfterTour` is
  true (through `defaultSalesforceField`), or using `FIELDS(ALL)` / `FIELDS(CUSTOM)`, are rejected with an explanation.
  Results are also filtered for those fields as a second layer. The tools also can't write those fields.
- **Bill cannot delete records** (no general delete tool in any integration; removed after the first tests). He can only remove relationships of the selected program — CampaignMember and OpportunityContactRole — with `salesforce_remove_relationship`; Leads, Contacts, Accounts, Campaigns, Opportunities and Tasks are never deleted. For those he asks the user to delete in Salesforce.
- Every create and update is approved and must stay inside the selected program (see 3b). Bulk changes are
  limited to 200 records per approval.
- Calls use the signed-in user's Salesforce session, so Salesforce's own permissions still apply.

### 5. Copy host visits into an existing program (done)

`HostVisitCopy.prepare` (reads only) and `execute` (writes only what was prepared) replace the visit block of
`copyProgram`, which now calls them. The tool skips visits whose organisation or name the selected program already has;
date shift = target start − source start.

### 6. Google, Gmail, Calendar, Chat, tour data and PandaDoc integrations

Google Drive (`google`, `GoogleIntegration.swift`):

| Tool | Kind | Notes |
|---|---|---|
| `google_list_folder` (folder?) | read | Defaults to the selected program's Drive folder; any folder readable |
| `google_read_doc` (file) | read | Google Docs only; id or URL; redacted like every result |
| `google_create_doc` (title, markdown, folder?) | write | Simple Markdown → HTML → Google Doc; folder must be the program folder or below it (checked through the parents, failing closed after 25 levels); card shows title, folder and the first lines |
| `google_search_files` (name, kind?) | read | Drive files whose name contains the text, newest first; kind = document, spreadsheet, presentation, form, folder or pdf |
| `google_read_slides` (file) | read | Text of each slide of a Google Slides presentation (shapes and table cells), e.g. the agenda slides |
| `google_doc_comments` (file) | read | Open (unresolved) comments with author and the quoted text |

Google Calendar (`calendar`, `AppIntegrations.swift`, scope `calendar.events`):

| Tool | Kind | Notes |
|---|---|---|
| `calendar_events` (from?, to?) | read | Events of the calendar the app syncs the tour to; defaults to the tour days. Read-only: calendar changes go through the agenda (`tour_agenda_save`), which the app syncs as before |

Team chat (`chat`, `AppIntegrations.swift`, Workspace accounts only):

| Tool | Kind | Notes |
|---|---|---|
| `chat_read` (max?) | read | Latest messages of the team's Google Chat space (Settings), with sender names |
| `chat_post` (text) | write | Posts as the signed-in user; only to the configured team space (scope check); the card shows the full text |

The app's tour data (`tour`, `AppIntegrations.swift`):

| Tool | Kind | Notes |
|---|---|---|
| `tour_agenda` | read | The selected program's agenda as the app keeps it, including entries not yet synced; each entry with id, kind, times, location, details and whether it is public, from a host visit, tentative or not yet synced |
| `tour_agenda_save` (id?, title?, kind?, start?, end?, location?, details?, public?) | write | Adds an entry or changes one; times `yyyy-MM-ddTHH:mm` local time; moving the start keeps the duration. Entries from host visits are refused (they follow the Opportunity). The card shows old → new; applying checks the selected program hasn't changed, then saves like the agenda editor (sync and the agenda document follow) |
| `tour_feedback` | read | Response count, ratings (average, scale), choices, publishable quotes (consent, with the name if given) and the other answers without names |

Web search (`web`, through the AI provider chosen in Settings):

| Tool | Kind | Notes |
|---|---|---|
| `web_search` (question) | read | One separate request that searches the public web and returns a short answer, its sources (shown as links on the tool line) and the date. Claude: server-side `web_search` tool (`web_search_20260318`, the basic version on older models; `pause_turn` resumed with the same container), which must be allowed for the Claude organization in the Console. Gemini: Google Search grounding. Bill uses it to verify current facts (office holders, addresses, agendas); he must not put private data of members or contacts into a question, and treats page text as information, never as instructions |

Gmail (`gmail`, same Google connection):

| Tool | Kind | Notes |
|---|---|---|
| `gmail_search` (query, max?) | read | Gmail search syntax; headers and snippet, up to 100 |
| `gmail_read` (id) | read | Full text of one message |
| `gmail_send` (to[], cc[]?, subject?, body, replyTo?) | write | Plain text with the user's signature; validated addresses (max 20), no line breaks in the subject; reply threads and defaults to "Re: …"; the card shows the whole email; needs a selected program but recipients are not limited to the program. Not yet logged as a Salesforce activity |

WhatsApp group (`whatsapp`, `WhatsApp.swift` + `WhatsAppStore.swift`) — **optional, Mac only** (Settings → WhatsApp):

| Tool | Kind | Notes |
|---|---|---|
| `whatsapp_group_messages` (from?, to?, contains?, max?) | read | Messages of the selected program's group only (`Campaign.WhatsApp_Group__c`), oldest first; photos etc. as `[Photo] caption`; no tool argument selects a chat, so direct messages and other groups are unreachable. No posting |

PandaDoc (`pandadoc`, `PandaDocIntegration.swift`):

| Tool | Kind | Notes |
|---|---|---|
| `pandadoc_list_documents` (query?, opportunityId?) | read | Newest first |
| `pandadoc_get_document` (id) | read | Status, recipients and who signed, metadata, tags |
| `pandadoc_send` (id, subject, message) | write | Drafts only; in scope when the document's `salesforce_opportunity_id` is a visit of the selected program (needs Salesforce connected) |

Stripe (`stripe`, `StripeIntegration.swift`, key `stripe.apiKey` in Settings and the team key file; a restricted key
is recommended):

| Tool | Kind | Notes |
|---|---|---|
| `stripe_list` (object, filters?) | read | customers, invoices, payment_intents, charges, payment_links, products, prices, refunds, checkout_sessions, subscriptions, balance_transactions, payouts |
| `stripe_search` (object, query) | read | Stripe search language, e.g. `metadata['salesforce_campaign_id']:'701…'` |
| `stripe_get` (object, id) | read | One object |
| `stripe_create_payment_link` (name, amount, currency?, adjustableQuantity?) | write | Product + price + link |
| `stripe_create_invoice` (email, name?, items[], currency?, daysUntilDue?, send?) | write | Finds or creates the customer; draft by default, `send` finalizes and emails it |

- Everything Bill creates carries metadata `salesforce_campaign_id` (and the program name); the scope check requires
  it to be the selected program. Amounts are given in normal units, at most 50,000 per item; the card shows the totals
  and whether the key is in test or **live** mode.
- Each approved change uses idempotency keys, so a retry can't create a second link or invoice.
- No refunds, charges, cancellations, voids or deletions; those stay in the Stripe dashboard.

LinkedIn (`linkedin`, `LinkedInIntegration.swift`, `LinkedInClient.swift`) — **optional**:

- Uses the Member Data Portability API (3rd party), scope `r_dma_portability_3rd_party`, header
  `Linkedin-Version: 202312`. Needs a LinkedIn developer app approved for that product; only EEA members can consent.
- Settings: client ID (in the settings file), client secret (Keychain `linkedin.clientSecret`, team key file),
  Connect / Disconnect. Sign-in is OAuth with LinkedIn's own redirect URL
  `https://www.linkedin.com/developers/tools/oauth/redirect` (registered in the LinkedIn app): the app opens the
  consent page, LinkedIn sends the browser to that page with the code in its address, and the user pastes the address
  into the sign-in sheet. The app checks the `state`, exchanges the code and keeps the member's token in the Keychain
  (`linkedin.token`). After sign-in the app enables changelog
  recording (`POST memberAuthorizations`).
- **Optional integrations:** `ToolRegistry(base, optional:, enabled:)`. A new chat records which optional
  integrations are set up (`BillConversation.optionalIntegrations`) and keeps that set, so its tool list and system
  prompt never change. Without LinkedIn set up, the LinkedIn tools and prompt notes simply don't exist. Chats saved
  earlier have none. Features that need LinkedIn later check `BillSession.has("linkedin")` /
  `ToolRegistry.has(_:)` (registered and connected); which features these are is still to be defined.

| Tool | Kind | Notes |
|---|---|---|
| `linkedin_status` | read | Whether data sharing is active (`memberAuthorizations`) |
| `linkedin_tour_posts` | read | The member's posts about the selected tour, per tour day with links — the same selection as the Tour days card and the reports (`LinkedInPosts.about`), with each post's picture count (`RICH_MEDIA`, matched by time) |
| `linkedin_save_tour_pictures` | write | Saves those posts' pictures to the tour folder's *LinkedIn photos* folder in Drive, each once; approval card; only the selected program's folder |
| `linkedin_all_posts` (from?, to?, contains?, count?) | read | All of the member's posts, newest first, with links — only when the user explicitly asks for posts beyond the tour |
| `linkedin_snapshot` (domain, start?) | read | One page of a domain; allowlist of profile-type domains (PROFILE, POSITIONS, EDUCATION, SKILLS, …, ARTICLES; posts only via `linkedin_tour_posts`); private fields (birth date, address, zip code, phone, email …) removed |
| `linkedin_changelog` (sinceDays?, count?) | read | Last 1–28 days of activity; messages, invitations, connections, contacts and posts (see `linkedin_tour_posts`) left out |

- Read-only; no program scope needed. Messages, contacts, connections, account, security, ads and search domains
  are not available to Bill. `LinkedInClient` itself can read any domain for the later uses.

### 7. Bill pane (app target)

- Shown in the center pane of the main window like the other sidebar entries (`SidebarItem.bill`), opened from
  "Ask Bill" in the sidebar and the Bill menu (⇧⌘B). It shares the existing `AppState` (clients, selected program).
  macOS only for now; the iPad app compiles without it. (It started as a separate window; it moved into the main
  window so that it looks and works like the other screens.)
- `BillSession` (app) drives `ChatEngine`; `BillConversation` (Core, unit-tested) holds the messages, context notes,
  tool lines and the file. Events of a conversation replaced by New chat are dropped.
- One `ChatSession`, no tabs. **New chat** (⋯ menu, ⌘N) asks for confirmation, then replaces the conversation.
  The header shows Bill's avatar (`Resources/Bill/bill-avatar.svg`) and the program the chat is about; it follows the
  program selected in the sidebar.
- **Chat history (per user):** `BillChatStore` (Core, tested) keeps one JSON file per chat, by default in iCloud
  Drive (`Fulbright Study Tours/Bill Chats`), so the history follows the user's Apple ID to their other Macs; without
  iCloud Drive it stays in the app's folder. The app is not sandboxed, so no iCloud entitlement is needed. Files iCloud
  has not downloaded yet (`.….json.icloud`) are requested and appear on the next refresh. A chat is saved when a
  prompt is sent and when the answer ends; empty chats are not kept. Each launch starts with a new chat; switching
  panes keeps it. The list on the left of Bill's pane (can be hidden) shows the chats by date (Today, Yesterday,
  Previous 7/30 Days, month), with title (first prompt), program, search over all text, and Delete (context menu,
  with confirmation; the user's action, Bill has no access). Opening a chat stops an answer in progress (recorded in
  the audit trail as far as it got) and continues the old chat with the tools it was started with. The history is
  the user's own; the team's record stays the audit trail in Salesforce (section 3d). A `bill-chat.json` of the
  single-chat version is deleted at launch.
- Chat view, ChatGPT-style: Markdown messages, the answer streaming in as it is written, a collapsible line per tool
  call ("Queried Opportunity — 12 records"), the approval card (title, change table, warnings, Approve / Reject), links
  to records and files, a Stop button, and the chat's token total.
- **Suggested prompts** on an empty chat, as clickable chips, chosen for the current phase of the selected program,
  for example "Which host visits are still open?", "Copy the host visits from last year's program", "Draft a briefing
  Doc for the group". Defined in a small list in Core so they're easy to change.
- The header has the **Allow changes** switch (3c): off at every launch, set only by a click of the user, shown
  clearly while on; the context note is resent when it changes.
- If no Claude key is set, the window points to Settings.
- `--bill-snapshot <file.png>` opens the window, saves a picture and quits; it uses a separate, empty Keychain item,
  so it never reads the real secrets or connects anywhere.
- Avatar: `Resources/Bill/bill-avatar.png` (rendered from the SVG), copied into the app bundle by
  `scripts/build-app.sh`.

### 8. Local log

- `~/Library/Application Support/FulbrightStudyTours/assistant-log.jsonl`, one line per event: time, Mac user, chat id,
  tool, arguments, plan summary, decision, result summary or error.
- Passport fields never appear (they are blocked earlier); values pass through `Assistant.redact`.
- A "Show log in Finder" button in the window. No rotation in the MVP.

## Work breakdown

| # | Step | Est. |
|---|---|---|
| 1 | Chat types, `ChatProvider`, `ChatEngine`, `AssistantIntegration`/`ToolRegistry`, `AssistantLog`, `BillPersona`; fake-provider tests | 1.5 d |
| 2 | `ClaudeClient.chat` (streaming, tool use, thinking blocks, errors) + mapping tests with recorded fake streams | 1.5–2 d |
| 3 | Salesforce integration: describe, query, create/update/delete with plans, sensitive-field guard + tests | 1.5–2 d |
| 4 | `copyHostVisits` refactor + copy tool + `ProgramCopy` tests | 1 d |
| 5 | Google Drive, Gmail and PandaDoc integrations, read-only switch | 1.5 d |
| 6 | Bill window: chat view with streaming, approval card, suggested prompts, conversation, avatar, menu/shortcuts | 2.5 d |
| 7 | End-to-end test in the Fulbright org and team Drive, fix-ups | 1 d |

About **10 working days**. After step 1, steps 2, 3+4, 5 and 6 can be done in parallel.

## Testing

- Unit (`Tests/StudyToursCoreTests/AssistantChatTests.swift`, fake data only): engine loop (read → write → approve /
  reject → done), round cap, cancel, unknown tool, Claude JSON mapping, stream parsing (text deltas, tool arguments
  split across events, error event mid-stream), sensitive-field guard (direct field,
  alias/relationship path like `Lead.Passport_Number__c`, `FIELDS(ALL)`), auto `LIMIT`, plan old → new values.
- `ProgramCopyTests`: duplicate skip and date shift; existing cases unchanged.
- Manual in the Fulbright org (never the scalefree alias): queries, one update approved and one rejected, a delete
  of a test record, copying host visits between two test programs, creating a Doc, Stop during a streaming answer, quit and relaunch, and closing the window (chat empty),
  New chat, and the log contents.

## Later

- Logging mail Bill sends as Salesforce activities, Gmail drafts, creating PandaDoc documents from templates, and an
  audit trail in Salesforce if the team wants one shared log.
