# Bill — assistant chat MVP plan

**Bill** (a nod to Senator J. William Fulbright) is a ChatGPT-style assistant in its own window: one conversation where a team member asks Claude to look
things up and change records. The first release uses Claude only and covers Salesforce (open access) and Google Docs/Drive. It is built so
that further services (Stripe, Gmail, PandaDoc …) can be added as integrations without changing the chat.

## Scope of the first release

**In**

- Claude as the only provider (the Settings model and API key already in use).
- **Open Salesforce access:** the assistant can describe objects, run any SOQL query, and create, update or delete
  records of any object. Every change is shown first and needs Approve.
- Google: read a Doc, create a Doc in a Drive folder.
- A "copy host visits" tool that applies the existing `ProgramCopy` rules, because doing that through raw record
  creates would skip the field exclusions and date shift.
- An integration interface so new services only add tools.
- A Bill window with one conversation and a "New chat" button. The conversation is saved and restored after a restart; "New chat" replaces it (no list of older chats).
- Streaming answers (text appears as it is written).
- Suggested prompts on an empty chat.
- A local JSONL log of every tool call and every approved/rejected change.

**Out (later)**

- Stripe, Gemini, Gmail.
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
Bill window (Window scene)
 └─ ChatSession  (@Observable, @MainActor: transcript, streaming text, pending approval, running task)
                     │
                     ▼
               ChatEngine (Core, pure loop) ──► ClaudeChatProvider  (behind ChatProvider protocol)
                     │
                     ▼
               ToolRegistry ◄── integrations: SalesforceIntegration, GoogleIntegration, (later Stripe, Gmail …)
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
are retried twice. The protocol is the extension point for Gemini later; nothing else depends on Claude.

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
   - **read** → run, then send the result back (redacted, capped at about 30 KB, with a "truncated" flag).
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
- keeps answers concise and factual, asks when something is unclear, and declines politely what he may not do
  (passport data, changes outside the selected program).

The same voice applies to the app's own text in the Bill window: the empty-chat greeting ("Good morning. How may I be
of service to the delegation today?"), suggested prompts ("Kindly list the host visits that are still awaiting
confirmation"), and approval card titles ("May I proceed to update 3 host visits?"). Buttons stay plain ("Approve",
"Reject", "Stop") so they are quick to read.

The tone has a small cost: formal phrasing makes answers a little longer. The "concise" instruction keeps that in check;
check the length on real questions during the end-to-end test and tune the persona text if needed.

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
| Account | read-only (organisations are shared across programs) |
| Any other object | read-only |
| New Lead / Contact | not supported yet: Bill cannot create members or officials (add later together with the CampaignMember / contact role in one plan) |
| Google Drive file or folder | it is the program's Drive folder or inside it (checked through the parent chain) |
| New Google Doc | its parent folder is the program folder or a subfolder of it |

Membership is checked with fresh queries when the plan is made, not from what Claude says. Ids are validated (15/18
alphanumerics) before they go into SOQL, and 15- and 18-character ids are treated as the same record. An update that
changes a link field (for example `CampaignId`) is also checked as a new link, so a visit cannot be moved out of the program. The approval card names the
program the change applies to. If the user selects another program while Bill is answering, an open approval is
rejected and the next message uses the new program.

### 4. Salesforce integration (open access)

| Tool | Kind | Notes |
|---|---|---|
| `salesforce_describe` (object) | read | Fields with label, type, picklist values, creatable/updateable; list of objects if none is given |
| `salesforce_query` (soql) | read | Any SOQL; adds `LIMIT 200` if missing; returns records + `totalSize` + record URLs |
| `salesforce_create` (object, records[]) | write | Composite create, up to 200 records |
| `salesforce_update` (object, updates[{id, fields}]) | write | Plan reads current values first so the card shows old → new |
| `salesforce_delete` (object, ids[]) | write | Plan lists names; card warns that deletes go to the Salesforce recycle bin |
| `salesforce_copy_host_visits` (sourceProgramId, visitIds[]?) | write | Copies into the **selected** program (no target argument); applies `ProgramCopy` rules and recreates contact roles; all visits if no ids are given; skips organisations or names the selected program already has (listed on the card); at most 200 per change. Shares `HostVisitCopy` with the app's "Copy program" |

`systemNotes` explain the mapping (program = Campaign, host visit = Opportunity, member = Lead, official = Contact) and
the custom field names from `SFMap`, so Claude writes correct SOQL without guessing.

**Guards that stay even with open access** (enforced in Swift, not by the prompt):

- **Passport and emergency data is blocked.** Queries naming any `ParticipantField` where `isDeletableAfterTour` is
  true (through `defaultSalesforceField`), or using `FIELDS(ALL)` / `FIELDS(CUSTOM)`, are rejected with an explanation.
  Results are also filtered for those fields as a second layer. The tools also can't write those fields.
- Every create, update and delete is approved and must stay inside the selected program (see 3b). Bulk changes are
  limited to 200 records per approval.
- Calls use the signed-in user's Salesforce session, so Salesforce's own permissions still apply.

### 5. Refactor: copy host visits into an existing program

Move the "host visits + contact roles" block of `copyProgram` (`SalesforceClient.swift:551-602`) into
`copyHostVisits(_ ids:from:to:shiftDays:fallbackClose:)`; `copyProgram` calls it with all visits. New `ProgramCopy`
rules, with unit tests: skip visits whose Account is already in the target program; date shift = target start − source
start. The existing `ProgramCopyTests` must still pass.

### 6. Google integration

| Tool | Kind | Notes |
|---|---|---|
| `google_read_doc` (fileId or URL) | read | `documentText`, redacted |
| `google_list_folder` (folderId?) | read | Defaults to the selected program's Drive folder; any folder readable |
| `google_create_doc` (title, markdown, folderId?) | write | `upload(… convertTo: Google Doc)`; folder must be the program folder or inside it; card shows title, folder and the first lines |

### 7. Bill window (app target)

- New scene in `StudyToursApp`: `Window("Bill", id: "bill")`, opened from a toolbar button, a menu item and
  ⌘⇧B. It shares the existing `AppState` (clients, selected program).
- One `ChatSession`, no tabs. **New chat** (⌘N in the window) asks for confirmation, then replaces the conversation.
  The header shows Bill's avatar (`Resources/Bill/bill-avatar.svg`) and the program the chat is about; it follows the
  program selected in the main window.
- **One saved conversation:** after each completed turn the transcript is written to
  `~/Library/Application Support/FulbrightStudyTours/bill-chat.json` and restored on launch, so the user can carry on
  where they left off. A restored chat is sent to Claude unchanged (no trimming, which would invalidate Claude's saved
  reasoning; the context window is 1M tokens, and "New chat" starts fresh). An approval that was still open when the app quit is shown as
  "not run". The file passes through the same passport-field filter and `Assistant.redact` as the log. New chat
  deletes the file.
- Chat view, ChatGPT-style: Markdown messages, the answer streaming in as it is written, a collapsible line per tool
  call ("Queried Opportunity — 12 records"), the approval card (title, change table, warnings, Approve / Reject), links
  to records and files, a Stop button, and the chat's token total.
- **Suggested prompts** on an empty chat, as clickable chips, chosen for the current phase of the selected program,
  for example "Which host visits are still open?", "Copy the host visits from last year's program", "Draft a briefing
  Doc for the group". Defined in a small list in Core so they're easy to change.
- If no Claude key is set, the window points to Settings.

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
| 5 | Google integration (read, list, create) | 0.5 d |
| 6 | Bill window: chat view with streaming, approval card, suggested prompts, saved conversation, avatar, menu/shortcuts | 2.5 d |
| 7 | End-to-end test in the Fulbright org and team Drive, fix-ups | 1 d |

About **10 working days**. After step 1, steps 2, 3+4, 5 and 6 can be done in parallel.

## Testing

- Unit (`Tests/StudyToursCoreTests/AssistantChatTests.swift`, fake data only): engine loop (read → write → approve /
  reject → done), round cap, cancel, unknown tool, Claude JSON mapping, stream parsing (text deltas, tool arguments
  split across events, error event mid-stream), sensitive-field guard (direct field,
  alias/relationship path like `Lead.Passport_Number__c`, `FIELDS(ALL)`), auto `LIMIT`, plan old → new values.
- `ProgramCopyTests`: duplicate skip and date shift; existing cases unchanged.
- Manual in the Fulbright org (never the scalefree alias): queries, one update approved and one rejected, a delete
  of a test record, copying host visits between two test programs, creating a Doc, Stop during a streaming answer, quit and relaunch (chat restored),
  New chat, and the log contents.

## Later

- **Stripe:** `StripeIntegration` with a restricted key; read tools first, then payment links and invoices with
  approval.
- **Gemini:** a `GeminiChatProvider` behind the same protocol, chosen in Settings.
- Gmail drafts, PandaDoc, and an audit trail in Salesforce if the team wants one shared log.
