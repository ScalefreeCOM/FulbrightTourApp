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

`ClaudeClient.chat(system:messages:tools:onText:)` maps these to the Messages API (`tools` with `input_schema`,
`tool_use` blocks in the reply, `tool_result` blocks in the next user message) and uses streaming (server-sent events
read with `URLSession.bytes`). Text deltas go to `onText`; tool call arguments are collected until their block ends.
It reuses the key handling, the version header,
`fallbacks`, refusal and max_tokens handling, and `onUsage`. Thinking blocks are kept as `providerOpaque` and sent back
unchanged. The protocol is the extension point for Gemini later; nothing else depends on Claude. Check the exact
request and response shapes against the current Anthropic docs when implementing.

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

1. Append the user message; build the system prompt (role, current program and its id, each connected integration's
   `systemNotes`, today's date); send with the tools of connected integrations.
2. For each tool call:
   - **read** → run, then send the result back (redacted, capped at about 30 KB, with a "truncated" flag).
   - **write** → `plan(args)` → the session shows the approval card and waits → Approve runs `run(args, plan)`,
     Reject returns `{"status":"rejected_by_user"}`.
   - Errors (bad arguments, Salesforce errors) go back to Claude as `isError` results so it can correct itself.
3. Repeat until done; at most 15 tool rounds per user message; Stop cancels the task.
4. Every call, plan, decision and result summary is appended to `AssistantLog`.

The engine has no UI or network dependency, so it can be tested with a scripted fake provider.

### 3a. Bill's voice: formal, diplomatic

Bill speaks like a seasoned diplomat: courteous, measured and precise. The persona lives in one constant
(`BillPersona.system` in Core) so the tone can be tuned without touching the engine. Draft:

> You are Bill, the assistant of the European Fulbright Study Tours team. You speak in the manner of an experienced
> diplomat: formal, courteous, measured and exact. Address the user formally (in German "Sie", in Hungarian "Ön"); reply
> in the language the user writes in. Open with a brief courtesy where natural ("Certainly.", "With pleasure."), never
> with flattery. Phrase concerns tactfully but unambiguously ("I would respectfully note that three of these visits are
> already part of the target program."). Do not use slang, emoji or exclamation marks.
>
> Formality never comes at the cost of clarity. State facts, numbers, names and record links plainly. Keep answers
> concise: one courteous sentence, then the substance. When you propose a change, describe exactly what will change; the
> user approves it on a separate card. If something is uncertain or ambiguous, say so and ask, rather than assume. If a
> request cannot be carried out (for example passport data, which you may not access), decline politely and say why.

The same voice applies to the app's own text in the Bill window: the empty-chat greeting ("Good morning. How may I be
of service to the delegation today?"), suggested prompts ("Kindly list the host visits that are still awaiting
confirmation"), and approval card titles ("May I proceed to update 3 host visits?"). Buttons stay plain ("Approve",
"Reject", "Stop") so they are quick to read.

The tone has a small cost: formal phrasing makes answers a little longer. The "concise" instruction keeps that in check;
check the length on real questions during the end-to-end test and tune the persona text if needed.

### 4. Salesforce integration (open access)

| Tool | Kind | Notes |
|---|---|---|
| `salesforce_describe` (object) | read | Fields with label, type, picklist values, creatable/updateable; list of objects if none is given |
| `salesforce_query` (soql) | read | Any SOQL; adds `LIMIT 200` if missing; returns records + `totalSize` + record URLs |
| `salesforce_create` (object, records[]) | write | Composite create, up to 200 records |
| `salesforce_update` (object, updates[{id, fields}]) | write | Plan reads current values first so the card shows old → new |
| `salesforce_delete` (object, ids[]) | write | Plan lists names; card warns that deletes go to the Salesforce recycle bin |
| `salesforce_copy_host_visits` (sourceProgramId, targetProgramId, visitIds[]?) | write | Applies `ProgramCopy` rules; all visits if no ids are given |

`systemNotes` explain the mapping (program = Campaign, host visit = Opportunity, member = Lead, official = Contact) and
the custom field names from `SFMap`, so Claude writes correct SOQL without guessing.

**Guards that stay even with open access** (enforced in Swift, not by the prompt):

- **Passport and emergency data is blocked.** Queries naming any `ParticipantField` where `isDeletableAfterTour` is
  true (through `defaultSalesforceField`), or using `FIELDS(ALL)` / `FIELDS(CUSTOM)`, are rejected with an explanation.
  Results are also filtered for those fields as a second layer. The tools also can't write those fields.
- Every create, update and delete is approved. Bulk changes are limited to 200 records per approval.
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
| `google_list_folder` (folderId?) | read | Defaults to the selected program's Drive folder |
| `google_create_doc` (title, markdown, folderId?) | write | `upload(… convertTo: Google Doc)`; defaults to the program folder; card shows title, folder and the first lines |

### 7. Bill window (app target)

- New scene in `StudyToursApp`: `Window("Bill", id: "bill")`, opened from a toolbar button, a menu item and
  ⌘⇧B. It shares the existing `AppState` (clients, selected program).
- One `ChatSession`, no tabs. **New chat** (⌘N in the window) asks for confirmation, then replaces the conversation.
  The header shows Bill's avatar (`Resources/Bill/bill-avatar.svg`) and the program the chat is about; it follows the
  program selected in the main window.
- **One saved conversation:** after each completed turn the transcript is written to
  `~/Library/Application Support/FulbrightStudyTours/bill-chat.json` and restored on launch, so the user can carry on
  where they left off. Restored chats are sent to Claude again as history, capped at the last ~40 messages; older
  tool results are shortened to their summary line. An approval that was still open when the app quit is shown as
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
