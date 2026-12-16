import { AppError, HttpError } from '../platform';
import type { HostVisit, SalesforceFile } from '../core/types';
import { SalesforceClient } from './salesforce';
import { fieldNames } from './salesforceProgram';
import {
  TOPIC_DETAILS_LIMIT, newAddressee, newSigner, oneLineAddress, postalAddress, statusFromSalesforce, emptyRecord,
} from '../core/invitationLetter';
import type { Addressee, LetterRecord, Signer } from '../core/invitationLetter';

/**
 * Host visits (Opportunities on the program) and the Salesforce side of the invitation letters.
 * Port of the host-visit and letter parts of SalesforceClient.swift / SalesforceClient+Letters.swift (as committed).
 */

type Json = Record<string, any>;

const str = (v: unknown): string => (typeof v === 'string' ? v : '');
const trimmed = (v: unknown): string => str(v).trim();

/** Ids of a SOQL IN list, in chunks. */
function inLists(sf: SalesforceClient, ids: string[], size = 100): string[] {
  const out: string[] = [];
  for (let i = 0; i < ids.length; i += size) out.push(ids.slice(i, i + size).map((x) => `'${sf.esc(x)}'`).join(','));
  return out;
}

/** Salesforce date-times ("2027-05-12T09:30:00.000+0000") -> ISO 8601 UTC; undefined if empty or unreadable. */
export function sfDateTime(v: unknown): string | undefined {
  if (typeof v !== 'string' || v === '') return undefined;
  const fixed = v.replace(/([+-]\d{2})(\d{2})$/, '$1:$2');
  const t = new Date(fixed).getTime();
  return Number.isFinite(t) ? new Date(t).toISOString() : undefined;
}

/** Stage -> label in study-tour terms (Opportunity stages from the mapping). */
export function stageLabel(sf: SalesforceClient, stage: string): string {
  const m = sf.mapping;
  if (stage === m.get('hostVisit.stageIdentified')) return 'Identified';
  if (stage === m.get('hostVisit.stageLetterSent')) return 'Letter sent';
  if (m.list('hostVisit.stagesInDiscussion').includes(stage)) return 'In discussion';
  if (stage === m.get('hostVisit.stageConfirmed')) return 'Confirmed';
  if (stage === m.get('hostVisit.stageDeclined')) return 'Declined';
  return stage;
}

export const isDeclined = (sf: SalesforceClient, v: { stage: string }): boolean => v.stage === sf.mapping.get('hostVisit.stageDeclined');

/** "Street, Postal code City, Country" from an Account's billing address. */
export function accountAddress(acc: Json | undefined | null): string {
  const v = (k: string): string => trimmed(acc?.[k]);
  return oneLineAddress(v('BillingStreet'), v('BillingPostalCode'), v('BillingCity'), v('BillingCountry'));
}

/** Role value of the speakers (contact role), e.g. "Official". */
function officialRole(sf: SalesforceClient): string {
  return sf.mapping.list('hostVisit.officialRoleValue')[0] ?? 'Official';
}

/** Contacts linked to the visits with the contact role "Official": the speakers ("Name, Title"), per Opportunity. */
export function officialSpeakers(sf: SalesforceClient, ids: string[]): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  for (const list of inLists(sf, ids)) {
    const rows = sf.query(`SELECT OpportunityId, Contact.Name, Contact.Title FROM OpportunityContactRole WHERE OpportunityId IN (${list}) AND Role = '${sf.esc(officialRole(sf))}' ORDER BY IsPrimary DESC, Contact.LastName`);
    for (const r of rows) {
      const oid = str(r.OpportunityId), name = str(r.Contact?.Name);
      if (!oid || !name) continue;
      const title = trimmed(r.Contact?.Title);
      (out[oid] ??= []).push(title === '' ? name : `${name}, ${title}`);
    }
  }
  return out;
}

/** Files attached to the visits except the attendee-list spreadsheets (e.g. the host's own agenda). */
export function attachedDocuments(sf: SalesforceClient, ids: string[]): Record<string, SalesforceFile[]> {
  const out: Record<string, SalesforceFile[]> = {};
  for (const list of inLists(sf, ids)) {
    const rows = sf.query(`SELECT LinkedEntityId, ContentDocumentId, ContentDocument.LatestPublishedVersionId, ContentDocument.Title, ContentDocument.FileExtension, ContentDocument.ContentModifiedDate FROM ContentDocumentLink WHERE LinkedEntityId IN (${list})`);
    for (const r of rows) {
      const oid = str(r.LinkedEntityId), d = r.ContentDocument as Json | undefined, vid = str(d?.LatestPublishedVersionId);
      if (!oid || !d || !vid) continue;
      const ext = str(d.FileExtension).toLowerCase();
      if (ext === 'xlsx' || ext === 'xlsm') continue; // attendee-list forms are handled in the desktop app
      (out[oid] ??= []).push({
        id: vid, documentId: str(r.ContentDocumentId), title: str(d.Title) || 'Attachment', fileExtension: ext,
        modified: sfDateTime(d.ContentModifiedDate),
      });
    }
  }
  return out;
}

export interface HostVisitOptions {
  /** Speakers and documents need two more queries; the letter overview does not need them. Default true. */
  extras?: boolean;
}

export function hostVisits(sf: SalesforceClient, programId: string, opts: HostVisitOptions = {}): HostVisit[] {
  const m = sf.mapping;
  const visitStart = m.get('hostVisit.visitStart'), visitEnd = m.get('hostVisit.visitEnd'), deadline = m.get('hostVisit.listDeadline');
  const recipient = m.get('hostVisit.recipient'), rel = m.get('hostVisit.recipientRelationship'), greeting = m.get('contact.greeting');
  const locationField = m.get('hostVisit.location');
  const hasLocation = fieldNames(sf, 'Opportunity').has(locationField);
  const rows = sf.query(
    `SELECT Id, Name, StageName, AccountId, Account.Name, ${visitStart}, ${visitEnd}, ${deadline}, ${recipient}, ${rel}.Name, ${rel}.Email, ${rel}.${greeting}, `
    + `Account.BillingStreet, Account.BillingPostalCode, Account.BillingCity, Account.BillingCountry${hasLocation ? `, ${locationField}` : ''} `
    + `FROM Opportunity WHERE CampaignId = '${sf.esc(programId)}' ORDER BY ${visitStart} NULLS LAST, Name`);
  const ids = rows.map((r) => str(r.Id)).filter(Boolean);
  const extras = opts.extras !== false;
  const speakers = extras ? officialSpeakers(sf, ids) : {};
  const documents = extras ? attachedDocuments(sf, ids) : {};
  return rows.map((r) => {
    const id = str(r.Id);
    const rec = r[rel] as Json | undefined;
    const own = trimmed(r[locationField]);
    const visit: HostVisit = {
      id, name: str(r.Name), stage: str(r.StageName),
      accountId: str(r.AccountId) || undefined, organization: str(r.Account?.Name),
      visitStart: sfDateTime(r[visitStart]), visitEnd: sfDateTime(r[visitEnd]),
      listDeadline: str(r[deadline]) || undefined,
      recipientId: str(r[recipient]) || undefined,
      recipientName: str(rec?.Name), recipientEmail: str(rec?.Email), recipientGreeting: str(rec?.[greeting]),
      location: own === '' ? accountAddress(r.Account) : own,
      speakers: speakers[id] ?? [],
      documents: documents[id] ?? [],
    };
    return visit;
  });
}

/** Writes an agenda change back to the host visit (time and meeting address), so the database stays the truth. */
export function updateVisitTime(sf: SalesforceClient, visitId: string, start: string, end: string, location: string): void {
  const s = sfDateTime(start), e = sfDateTime(end);
  if (!s || !e) throw new AppError('The visit time is not a valid date and time.');
  if (new Date(e).getTime() < new Date(s).getTime()) throw new AppError('The visit cannot end before it starts.');
  const m = sf.mapping;
  const f: Json = { [m.get('hostVisit.visitStart')]: s, [m.get('hostVisit.visitEnd')]: e };
  const locationField = m.get('hostVisit.location');
  if (fieldNames(sf, 'Opportunity').has(locationField)) f[locationField] = location.trim() === '' ? null : location.trim();
  try { sf.call('PATCH', `/sobjects/Opportunity/${visitId}`, f); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
}

// MARK: Accounts and contacts of the hosts

export function searchAccounts(sf: SalesforceClient, text: string): { id: string; name: string; website: string }[] {
  const t = SalesforceClient.likeEsc(text.trim());
  if (t === '') return [];
  return sf.query(`SELECT Id, Name, Website FROM Account WHERE Name LIKE '%${t}%' ORDER BY Name LIMIT 50`)
    .map((r) => ({ id: str(r.Id), name: str(r.Name), website: str(r.Website) }));
}

export function contacts(sf: SalesforceClient, accountId: string): { id: string; name: string; email: string; title: string }[] {
  return sf.query(`SELECT Id, Name, Email, Title FROM Contact WHERE AccountId = '${sf.esc(accountId)}' ORDER BY LastName`)
    .map((r) => ({ id: str(r.Id), name: str(r.Name), email: str(r.Email), title: str(r.Title) }));
}

export interface PersonRef { kind: 'contact' | 'lead'; id: string; name: string; email: string; organization: string }

/** Existing Contacts and (unconverted) Leads with this email address; duplicate check before anything is created. */
export function findPeopleByEmail(sf: SalesforceClient, email: string): PersonRef[] {
  const e = sf.esc(email.trim().toLowerCase());
  if (e === '') return [];
  const cs = sf.query(`SELECT Id, Name, Email, Account.Name FROM Contact WHERE Email = '${e}' LIMIT 10`)
    .map((r): PersonRef => ({ kind: 'contact', id: str(r.Id), name: str(r.Name), email: str(r.Email), organization: str(r.Account?.Name) }));
  const ls = sf.query(`SELECT Id, Name, Email, Company FROM Lead WHERE Email = '${e}' AND IsConverted = false LIMIT 10`)
    .map((r): PersonRef => ({ kind: 'lead', id: str(r.Id), name: str(r.Name), email: str(r.Email), organization: str(r.Company) }));
  return [...cs, ...ls];
}

/** Existing Contacts and Leads with the same first and last name (used when the email differs). */
export function findPeopleByName(sf: SalesforceClient, firstName: string, lastName: string): PersonRef[] {
  if (lastName.trim() === '') return [];
  const f = sf.esc(firstName.trim()), l = sf.esc(lastName.trim());
  const cs = sf.query(`SELECT Id, Name, Email, Account.Name FROM Contact WHERE FirstName = '${f}' AND LastName = '${l}' LIMIT 10`)
    .map((r): PersonRef => ({ kind: 'contact', id: str(r.Id), name: str(r.Name), email: str(r.Email), organization: str(r.Account?.Name) }));
  const ls = sf.query(`SELECT Id, Name, Email, Company FROM Lead WHERE FirstName = '${f}' AND LastName = '${l}' AND IsConverted = false LIMIT 10`)
    .map((r): PersonRef => ({ kind: 'lead', id: str(r.Id), name: str(r.Name), email: str(r.Email), organization: str(r.Company) }));
  return [...cs, ...ls];
}

// MARK: Invitation letters: fields

/** Mapping keys of the letter fields on the Opportunity (group hostVisit). */
const LETTER_KEYS = ['letterStatus', 'letterDocument', 'letterAddressee', 'letterAddresseeChecked', 'letterSigningId'] as const;
export type LetterKey = (typeof LETTER_KEYS)[number];

const letterField = (sf: SalesforceClient, key: LetterKey): string => sf.mapping.get(`hostVisit.${key}`);

/** Letter fields of the mapping that are missing ("Object.Field"; empty = the workflow can store its state). */
export function missingLetterFields(sf: SalesforceClient): string[] {
  const opp = fieldNames(sf, 'Opportunity'), program = fieldNames(sf, 'Campaign');
  const m = sf.mapping;
  return [
    ...LETTER_KEYS.map((k) => letterField(sf, k)).filter((f) => !opp.has(f)).map((f) => `Opportunity.${f}`),
    ...[m.get('program.letterSigner1'), m.get('program.letterSigner2'), m.get('program.topic')].filter((f) => !program.has(f)).map((f) => `Campaign.${f}`),
  ];
}

/** Letter state per Opportunity (only the fields the org has). */
export function invitationLetters(sf: SalesforceClient, ids: string[]): Record<string, LetterRecord> {
  const out: Record<string, LetterRecord> = {};
  if (ids.length === 0) return out;
  const have = fieldNames(sf, 'Opportunity');
  const fields = LETTER_KEYS.map((k) => letterField(sf, k)).filter((f) => have.has(f));
  if (fields.length === 0) return out;
  const f = (k: LetterKey): string => letterField(sf, k);
  for (const list of inLists(sf, ids)) {
    for (const r of sf.query(`SELECT Id, ${fields.join(', ')} FROM Opportunity WHERE Id IN (${list})`)) {
      const id = str(r.Id);
      if (!id) continue;
      const rec = emptyRecord();
      rec.status = statusFromSalesforce(str(r[f('letterStatus')]));
      rec.documentUrl = str(r[f('letterDocument')]);
      rec.addresseeId = str(r[f('letterAddressee')]) || undefined;
      rec.signingId = str(r[f('letterSigningId')]);
      rec.addresseeCheckedAt = sfDateTime(r[f('letterAddresseeChecked')]);
      out[id] = rec;
    }
  }
  return out;
}

/** Writes letter fields on the Opportunity. Keys are mapping keys without the group; null clears a field. */
export function updateLetter(sf: SalesforceClient, visitId: string, values: Partial<Record<LetterKey, string | null>>): void {
  const have = fieldNames(sf, 'Opportunity');
  const body: Json = {};
  for (const [key, value] of Object.entries(values)) {
    const field = letterField(sf, key as LetterKey);
    if (have.has(field)) body[field] = value ?? null;
  }
  if (Object.keys(body).length === 0) return;
  try { sf.call('PATCH', `/sobjects/Opportunity/${visitId}`, body); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
}

export function setStage(sf: SalesforceClient, visitId: string, stage: string): void {
  sf.call('PATCH', `/sobjects/Opportunity/${visitId}`, { StageName: stage });
}

// MARK: Invitation letters: people

/** VIP contacts linked to the visits as contact roles: possible addressees, with what is needed to check them. */
export function letterAddressees(sf: SalesforceClient, ids: string[]): Record<string, Addressee[]> {
  const out: Record<string, Addressee[]> = {};
  if (ids.length === 0) return out;
  const m = sf.mapping;
  const vip = m.get('contact.vip'), greetingField = m.get('contact.greeting');
  const contact = fieldNames(sf, 'Contact');
  if (!contact.has(vip)) return out;
  const greeting = contact.has(greetingField) ? `, Contact.${greetingField}` : '';
  for (const list of inLists(sf, ids)) {
    const rows = sf.query(
      'SELECT OpportunityId, IsPrimary, ContactId, Contact.Name, Contact.FirstName, Contact.LastName, Contact.Salutation, '
      + `Contact.Title, Contact.Email, Contact.AccountId, Contact.Account.Name, Contact.LastModifiedDate${greeting} `
      + `FROM OpportunityContactRole WHERE OpportunityId IN (${list}) AND Contact.${vip} = true ORDER BY IsPrimary DESC, Contact.LastName`);
    for (const r of rows) {
      const oid = str(r.OpportunityId), cid = str(r.ContactId), c = r.Contact as Json | undefined;
      if (!oid || !cid || !c) continue;
      const a = newAddressee(cid, trimmed(c.Name), {
        firstName: trimmed(c.FirstName), lastName: trimmed(c.LastName), salutation: trimmed(c.Salutation),
        title: trimmed(c.Title), email: trimmed(c.Email), greeting: trimmed(c[greetingField]),
        accountId: str(c.AccountId) || undefined, accountName: str(c.Account?.Name),
        lastModified: sfDateTime(c.LastModifiedDate), isPrimary: r.IsPrimary === true,
      });
      const list2 = (out[oid] ??= []);
      if (!list2.some((x) => x.id === cid)) list2.push(a);
    }
  }
  return out;
}

/** Postal address of the host organization (Account billing address, several lines). */
export function accountPostalAddress(sf: SalesforceClient, accountId: string): string {
  const r = sf.query(`SELECT BillingStreet, BillingPostalCode, BillingCity, BillingCountry FROM Account WHERE Id = '${sf.esc(accountId)}' LIMIT 1`)[0];
  if (!r) return '';
  return postalAddress(str(r.BillingStreet), str(r.BillingPostalCode), str(r.BillingCity), str(r.BillingCountry));
}

/** Active users who can sign, with role and sponsoring organization if the org has those fields. */
export function letterSigners(sf: SalesforceClient): Signer[] {
  const have = fieldNames(sf, 'User');
  const roleField = sf.mapping.get('user.signatureRole'), orgField = sf.mapping.get('user.sponsoringOrganization');
  const extra = [roleField, orgField].filter((f) => have.has(f));
  const fields = ['Id', 'Name', 'Email', ...extra].join(', ');
  return sf.query(`SELECT ${fields} FROM User WHERE IsActive = true AND UserType = 'Standard' ORDER BY Name LIMIT 500`)
    .map((r) => newSigner(str(r.Id), str(r.Name), str(r.Email).toLowerCase(), str(r[roleField]), str(r[orgField])));
}

/** Saves a signer's role and sponsoring organization on the User (needs "Manage Users" for other users). */
export function saveSignerDefaults(sf: SalesforceClient, userId: string, role: string, organization: string): void {
  const have = fieldNames(sf, 'User');
  const roleField = sf.mapping.get('user.signatureRole'), orgField = sf.mapping.get('user.sponsoringOrganization');
  const f: Json = {};
  if (have.has(roleField)) f[roleField] = role.trim() === '' ? null : role.trim();
  if (have.has(orgField)) f[orgField] = organization.trim() === '' ? null : organization.trim();
  if (Object.keys(f).length === 0) throw new AppError('The user fields for role and sponsoring organization are missing in Salesforce. Deploy the Salesforce metadata package first.');
  try { sf.call('PATCH', `/sobjects/User/${userId}`, f); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
}

// MARK: Invitation letters: program (Campaign)

/** Sets the program's two signers (used for every invitation letter of the program). */
export function setProgramLetterSigners(sf: SalesforceClient, programId: string, userIds: string[]): void {
  const m = sf.mapping;
  const have = fieldNames(sf, 'Campaign');
  const [f1, f2] = [m.get('program.letterSigner1'), m.get('program.letterSigner2')];
  if (!have.has(f1) || !have.has(f2)) throw new AppError(`The fields ${f1} and ${f2} are not deployed on Program yet. Deploy the Salesforce metadata package first.`);
  try {
    sf.call('PATCH', `/sobjects/Campaign/${programId}`, { [f1]: userIds[0] ? userIds[0] : null, [f2]: userIds[1] ? userIds[1] : null });
  } catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
}

export function setProgramTopic(sf: SalesforceClient, programId: string, topic: string): string {
  const field = sf.mapping.get('program.topic');
  if (!fieldNames(sf, 'Campaign').has(field)) throw new AppError(`The field ${field} is not deployed on Program yet. Deploy the Salesforce metadata package first.`);
  const t = topic.trim().slice(0, 255);
  try { sf.call('PATCH', `/sobjects/Campaign/${programId}`, { [field]: t === '' ? null : t }); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
  return t;
}

function setField(sf: SalesforceClient, object: 'Campaign' | 'Contact', label: string, id: string, field: string, value: string): void {
  if (!fieldNames(sf, object).has(field)) throw new AppError(`The field ${field} is not deployed on ${label} yet. Deploy the Salesforce metadata package first.`);
  try { sf.call('PATCH', `/sobjects/${object}/${id}`, { [field]: value }); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
}

/** Saves the program's city (it is named in the letters). */
export const setProgramCity = (sf: SalesforceClient, programId: string, city: string): void =>
  setField(sf, 'Campaign', 'Program', programId, sf.mapping.get('program.city'), city.slice(0, 80));

/** Saves the greeting on the Contact (used in letters and emails). */
export const setContactGreeting = (sf: SalesforceClient, contactId: string, greeting: string): void =>
  setField(sf, 'Contact', 'Contact', contactId, sf.mapping.get('contact.greeting'), greeting);

/** Saves the background on the topic (for the AI). */
export function setProgramTopicDetails(sf: SalesforceClient, programId: string, details: string): string {
  const field = sf.mapping.get('program.topicDetails');
  if (!fieldNames(sf, 'Campaign').has(field)) throw new AppError(`The field ${field} is not deployed on Program yet. Deploy the Salesforce metadata package first.`);
  const t = details.trim();
  if (t.length > TOPIC_DETAILS_LIMIT) throw new AppError(`The additional information on the topic is too long (${t.length} of ${TOPIC_DETAILS_LIMIT} characters).`);
  try { sf.call('PATCH', `/sobjects/Campaign/${programId}`, { [field]: t === '' ? null : t }); }
  catch (err) { if (err instanceof HttpError) throw new AppError(err.detail); throw err; }
  return t;
}
