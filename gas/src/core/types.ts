/**
 * Shared data types. Everything here is plain, JSON-safe data (it travels through google.script.run):
 * dates are strings, "YYYY-MM-DD" for days and ISO 8601 (UTC) for points in time.
 * Mirrors Sources/StudyToursCore/Model/Models.swift.
 */

// MARK: Phases

export const PHASES = [
  { id: 0, title: 'Setup', short: 'Setup', summary: 'Create the tour, assign team roles, create the Drive folder and link the program.', window: [-110, -100] },
  { id: 1, title: 'Host Outreach & Confirmation', short: 'Host Outreach', summary: 'Contact host institutions, track confirmations and capture which participant data each host needs.', window: [-100, -62] },
  { id: 2, title: 'Program & Promotion', short: 'Program & Promotion', summary: 'Tentative and final agenda, flyer, two marketing waves, FAQ for the email assistant.', window: [-80, -30] },
  { id: 3, title: 'Registration & Data Quality', short: 'Registration', summary: 'Registrations come in as members of the tour program. Cleanse data and validate passports continuously.', window: [-76, -32] },
  { id: 4, title: 'Host Submissions & Logistics', short: 'Submissions & Logistics', summary: "Fill each host's attendee form and send it to the visit's recipient (desktop app); restaurants, city tour, final briefing.", window: [-31, -1] },
  { id: 5, title: 'Tour Days', short: 'Tour Days', summary: 'Attendance and emergency lists; urgent-only inbox.', window: [0, 0] },
  { id: 6, title: 'Wrap-up & Data Protection', short: 'Wrap-up', summary: 'Attendee feedback, the reports, campaigns for the thank-you letter and the feedback survey, and deletion of passport data with an audit log.', window: [1, 30] },
] as const;

export type PhaseId = 0 | 1 | 2 | 3 | 4 | 5 | 6;

// MARK: Participants (Salesforce Leads, "Members")

export const PARTICIPANT_FIELDS = [
  'firstName', 'lastName', 'email', 'phone', 'organization', 'title',
  'birthDate', 'nationality',
  'identificationType', 'passportNumber', 'passportExpiry', 'passportIssuingCountry',
  'dietary', 'emergencyContact', 'emergencyPhone',
] as const;

export type ParticipantField = (typeof PARTICIPANT_FIELDS)[number];

interface FieldInfo { label: string; german: string; mail: string }

export const FIELD_INFO: Record<ParticipantField, FieldInfo> = {
  firstName: { label: 'First name', german: 'Vorname', mail: 'first name' },
  lastName: { label: 'Last name', german: 'Nachname', mail: 'last name' },
  email: { label: 'Email', german: 'E-Mail', mail: 'email' },
  phone: { label: 'Phone', german: 'Telefon', mail: 'phone' },
  organization: { label: 'Organization', german: 'Organisation', mail: 'organization' },
  title: { label: 'Position', german: 'Funktion', mail: 'position' },
  birthDate: { label: 'Date of birth', german: 'Geburtsdatum', mail: 'date of birth' },
  nationality: { label: 'Citizenship', german: 'Staatsangehörigkeit', mail: 'citizenship' },
  identificationType: { label: 'ID type', german: 'Ausweisart', mail: 'type of document (passport or ID card)' },
  passportNumber: { label: 'Passport / ID number', german: 'Ausweis-/Passnummer', mail: 'passport/ID number' },
  passportExpiry: { label: 'ID expiry date', german: 'Gültig bis', mail: 'expiry date' },
  passportIssuingCountry: { label: 'Issuing country', german: 'Ausstellungsstaat', mail: 'issuing country' },
  dietary: { label: 'Dietary needs', german: 'Ernährung', mail: 'dietary needs' },
  emergencyContact: { label: 'Emergency contact', german: 'Notfallkontakt', mail: 'emergency contact' },
  emergencyPhone: { label: 'Emergency phone', german: 'Notfalltelefon', mail: 'emergency phone' },
};

const PASSPORT_FIELDS: ParticipantField[] = ['birthDate', 'nationality', 'identificationType', 'passportNumber', 'passportExpiry', 'passportIssuingCountry'];

/** Identity-document data that must be deleted after the tour. */
export const isPassportData = (f: ParticipantField): boolean => PASSPORT_FIELDS.includes(f);
export const isEmergencyData = (f: ParticipantField): boolean => f === 'emergencyContact' || f === 'emergencyPhone';
export const isDeletableAfterTour = (f: ParticipantField): boolean => isPassportData(f) || isEmergencyData(f);
export const isDateField = (f: ParticipantField): boolean => f === 'birthDate' || f === 'passportExpiry';

/** Fields cleared by the after-tour deletion (cannot be deselected). */
export const DEFAULT_SCRUB: ParticipantField[] = ['birthDate', 'identificationType', 'passportNumber', 'passportExpiry', 'passportIssuingCountry', 'emergencyContact', 'emergencyPhone'];

export interface Participant {
  /** Salesforce Lead id. */
  id: string;
  values: Partial<Record<ParticipantField, string>>;
}

export const pv = (p: Participant, f: ParticipantField): string => p.values[f] ?? '';

export function displayName(p: Participant): string {
  const n = `${pv(p, 'firstName')} ${pv(p, 'lastName')}`.trim();
  return n === '' ? '(no name)' : n;
}

// MARK: Tasks (the checklist: Salesforce Tasks on the program)

export interface TaskItem {
  /** Salesforce Task id. */
  id: string;
  phase: PhaseId;
  title: string;
  role: string;
  /** Due date relative to the tour start in days (negative = before the tour). */
  offsetDays: number;
  done: boolean;
  notes: string;
  ownerId?: string;
  ownerName?: string;
  /** "YYYY-MM-DD" */
  dueDate?: string;
}

// MARK: Host visits (Opportunities on the program)

export interface SalesforceFile {
  /** ContentVersion id (latest). */
  id: string;
  documentId: string;
  title: string;
  fileExtension: string;
  modified?: string;
}

export interface HostVisit {
  /** Opportunity id. */
  id: string;
  name: string;
  stage: string;
  accountId?: string;
  organization: string;
  visitStart?: string;
  visitEnd?: string;
  listDeadline?: string;
  recipientId?: string;
  recipientName: string;
  recipientEmail: string;
  recipientGreeting: string;
  /** Meeting address: the visit location if set, otherwise the organization's address. */
  location: string;
  /** Contacts linked with the role "Official", "Name, Title". */
  speakers: string[];
  documents: SalesforceFile[];
}

// MARK: Programs (Campaigns)

export interface ProgramRef { id: string; name: string }

export interface ProgramRecord {
  id: string;
  name: string;
  start: string;
  end: string;
  city: string;
  topic: string;
  /** Background on the topic for the AI; undefined = the org lacks the field. */
  topicDetails?: string;
  driveFolder?: string;
  agendaDocument?: string;
  knowledgeBase?: string;
  feedbackForm?: string;
  feedbackResponses?: string;
  reportExternal?: string;
  reportInternal?: string;
  letterSigner1?: string;
  letterSigner2?: string;
}

// MARK: Agenda

export type AgendaKind = 'Host visit' | 'Restaurant' | 'City tour' | 'Travel' | 'Team meeting' | 'Other';

export interface AgendaItem {
  title: string;
  kind: AgendaKind;
  start: string;
  end: string;
  location: string;
  details: string;
  publicItem: boolean;
  tentative?: boolean;
  /** The host visit (Opportunity) this entry comes from. */
  opportunityId?: string;
  googleEventId?: string;
}

// MARK: Cleansing

export interface FieldChange {
  participantId: string;
  participantName: string;
  field: ParticipantField;
  oldValue: string;
  newValue: string;
  reason: string;
}

export type IssueSeverity = 'info' | 'warning' | 'error';

export interface DataIssue {
  participantId: string;
  participantName: string;
  field?: ParticipantField;
  severity: IssueSeverity;
  message: string;
}

export interface CleansingReport { changes: FieldChange[]; issues: DataIssue[] }

// MARK: Misc

export interface SignedInUser { id: string; name: string; email: string }
