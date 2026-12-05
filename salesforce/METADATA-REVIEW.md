# Salesforce metadata changes — review

Package: `salesforce/force-app` (SFDX source format). **Additive only:** new custom fields and one new permission set.
No existing fields, objects, page layouts, automations or data are changed or deleted.

Deploy: validate first (check-only), then deploy, then assign the permission set to the team.

| Object | Field (API name) | Label | Type | Details | Purpose |
|---|---|---|---|---|---|
| Activity (Task & Event) | `Study_Tour_Phase__c` | Study Tour Phase | Picklist | values: 0 Setup, 1 Host Outreach, 2 Program and Promotion, 3 Registration, 4 Submissions and Logistics, 5 Tour Days, 6 Wrap-up | Marks a Task as checklist item of a study tour phase (0–6). Empty for all other activities. |
| Program (Campaign) | `Agenda_Document__c` | Agenda Document | Url |  | Link to the tour's copy of the agenda Slides template. |
| Program (Campaign) | `Feedback_Form__c` | Feedback Form | Url |  | Link to the tour's feedback form (a copy of the feedback form template); the app reads the responses for the report. |
| Program (Campaign) | `Feedback_Responses__c` | Feedback Responses | Url |  | Link to the Google Sheet with the feedback form's responses; chosen in the app from recent spreadsheets. |
| Program (Campaign) | `Report_External__c` | Report External | Url |  | Link to the tour report for publication (Google Doc); set when the app drafts it or chosen in the app from recent documents. Replaces `Feedback_Report__c`. |
| Program (Campaign) | `Report_Internal__c` | Report Internal | Url |  | Link to the internal tour report (Google Doc, not for publication); set when the app drafts it or chosen in the app from recent documents. |
| Program (Campaign) | `WhatsApp_Group__c` | Public WhatsApp Group | Text | length 255 | The study group's WhatsApp group as "Group name (group id)"; chosen in the app (Mac, optional). No messages or phone numbers. |
| Program (Campaign) | `Drive_Folder__c` | Drive Folder | Url |  | Link to the tour folder in the shared study-tour Drive folder; set when the app creates the folder. |
| Program (Campaign) | `Knowledge_Base__c` | Knowledge Base | Url | default: `knowledgeBaseURL` from the config file (filled in by `deploy.sh`) | Google Doc the email assistant uses; defaults to the shared knowledge base, can point to a program-specific doc. |
| Program (Campaign) | `Study_Tour_City__c` | Study Tour City | Text | length 80 | City/region of the tour; shown in the app header. |
| Member (Lead) | `Dietary_Needs__c` | Dietary Needs | Text | length 255 | Dietary requirements for restaurants (headcount in the app). |
| Member (Lead) | `Emergency_Contact_Name__c` | Emergency Contact Name | Text | length 120 | Emergency contact during the tour; deleted after the tour together with passport data. |
| Member (Lead) | `Emergency_Contact_Phone__c` | Emergency Contact Phone | Phone |  | Phone of the emergency contact; deleted after the tour. |
| Opportunity | `Attendee_List_Recipient__c` | Attendee List Recipient | Lookup | → Contact, on delete: SetNull | Contact who receives the filled attendee form. |
| Opportunity | `List_Deadline__c` | List Deadline | Date |  | Date the host needs the attendee list; shown and highlighted in the app. |
| Opportunity | `Visit_End__c` | Visit End | DateTime |  | End of the meeting with the host. |
| Opportunity | `Visit_Location__c` | Visit Location | TextArea |  | Meeting address if it differs from the host organization's address; shown on the agenda. |
| Opportunity | `Visit_Start__c` | Visit Start | DateTime |  | Start of the meeting with the host; drives the agenda. |

**16 fields.**

## Permission set `Fulbright_Study_Tours` (“Fulbright Study Tours”)

Access to the study tour fields used by the Fulbright Study Tours app. Assign to every team member.

| Field | Read | Edit |
|---|---|---|
| `Task.Study_Tour_Phase__c`, `Event.Study_Tour_Phase__c` | ✓ | ✓ |
| `Campaign.Agenda_Document__c` | ✓ | ✓ |
| `Campaign.Drive_Folder__c` | ✓ | ✓ |
| `Campaign.Feedback_Form__c` | ✓ | ✓ |
| `Campaign.Feedback_Responses__c` | ✓ | ✓ |
| `Campaign.Report_External__c` | ✓ | ✓ |
| `Campaign.Report_Internal__c` | ✓ | ✓ |
| `Campaign.WhatsApp_Group__c` | ✓ | ✓ |
| `Campaign.Knowledge_Base__c` | ✓ | ✓ |
| `Campaign.Study_Tour_City__c` | ✓ | ✓ |
| `Lead.Dietary_Needs__c` | ✓ | ✓ |
| `Lead.Emergency_Contact_Name__c` | ✓ | ✓ |
| `Lead.Emergency_Contact_Phone__c` | ✓ | ✓ |
| `Opportunity.Attendee_List_Recipient__c` | ✓ | ✓ |
| `Opportunity.List_Deadline__c` | ✓ | ✓ |
| `Opportunity.Visit_End__c` | ✓ | ✓ |
| `Opportunity.Visit_Location__c` | ✓ | ✓ |
| `Opportunity.Visit_Start__c` | ✓ | ✓ |

No object permissions, user permissions or app/tab settings are included — only field-level access to the new fields.

## Not included (decided against)

- `Study_Tour_Data__c` (JSON storage field) — replaced by individual fields and native records.
- Separate Host / Team objects — hosts are Opportunities, team = Salesforce users.

## Commands

`deploy.sh` copies the package to a temporary folder, fills in the values from `config/studytours.config.json`
(e.g. the default knowledge base URL) and runs the Salesforce CLI.

```bash
salesforce/deploy.sh validate <org-alias>   # check-only, changes nothing
salesforce/deploy.sh deploy <org-alias>
sf org assign permset --name Fulbright_Study_Tours --target-org <org-alias>
```

## Lead greeting (added with "Contacts from emails")

- `Lead.Greeting__c` (Text 100, not required) — new field, read/edit in `Fulbright_Study_Tours`.
- Flow `Lead_Default_Greeting` — before-save on Lead create/update, runs only when the greeting is empty and sets
  `Dear <first name>:` (`To whom it may concern:` without a first name). Changes nothing else. Production orgs store
  deployed flows as drafts; `deploy.sh deploy` activates the latest version.
- `LeadConvertSettings` — lead field mapping `Lead.Greeting__c` → `Contact.Greeting__c`, so converting a lead fills
  the required Contact greeting. **Deploying this replaces the org's custom lead field mappings** — retrieve the org's
  `LeadConvertSettings` first and merge if it has others (the Fulbright org had none).
