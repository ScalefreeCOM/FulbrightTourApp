import { AppError } from '../platform';
import { googleId, letterSampleText } from '../core/config';
import type { HostVisit, ProgramRecord } from '../core/types';
import {
  GREETING_LIMIT, bodyPrompt, checkQuestion, cityProblem, concerns, contactWarning, dateProblem, formalGreeting, greetingPrompt, parseGreeting, reviewMessage, defaultSigners, documentName, parseBody, parseCheck, proposedAddressee,
  statusLabel, statusSalesforceValue, statusStepIndex, values, zonedParts, DEFAULT_LETTER_FOLDER,
} from '../core/invitationLetter';
import type { Addressee, CityProblem, Concern, DateProblem, LetterRecord, LetterStatus, Signer } from '../core/invitationLetter';
import { Drive } from '../services/drive';
import {
  addComment, approval, canRequestApproval, cancelApproval, createLetterDocument, documentText, openComments, requestApproval, shareForReview,
} from '../services/docsLetters';
import { searchWeb } from '../services/bill/web';
import {
  parseResearch, quoteComment, researchQuestion, researchText, unconfirmedQuotes, usedQuotes, verifyQuotes,
} from '../core/letterResearch';
import type { Research } from '../core/letterResearch';
import { dateClaims, factCheck, factCheckQuestion, parseFactCheck } from '../core/letterFactCheck';
import type { FactCheck } from '../core/letterFactCheck';
import { loadProgram } from '../services/salesforceProgram';
import {
  accountPostalAddress, hostVisits, invitationLetters, isDeclined, letterAddressees, letterSigners, setStage, missingLetterFields,
  saveSignerDefaults, setProgramLetterSigners, setContactGreeting, setProgramCity, setProgramTopic, setProgramTopicDetails, stageLabel, updateLetter, updateVisitTime,
} from '../services/salesforceHosts';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';

/** Phase 1 (host outreach) and the invitation letters. Letters end as Google Docs; signing stays in the desktop app. */

/** A point in time as a day ('YYYY-MM-DD') in the tour's time zone. */
const dayOf = (d: Date): string => { const p = zonedParts(d); return [p.y, String(p.m).padStart(2, '0'), String(p.d).padStart(2, '0')].join('-'); };

/** The check of the program's dates against today and the planned visits, in the tour's time zone. */
function programDateProblem(program: ProgramRecord, visits: HostVisit[], now: Date): DateProblem | null {
  return dateProblem(program.start ?? '', program.end ?? '', visits.flatMap((v) => (v.visitStart ? [dayOf(new Date(v.visitStart))] : [])), dayOf(now));
}

const same15 = (a: string, b: string): boolean => a.slice(0, 15) === b.slice(0, 15);

/** A Salesforce id from the page (15 or 18 characters), checked before it goes into a URL or a query. */
function sfId(args: unknown, key: string): string {
  const v = need(args, key);
  if (!/^[A-Za-z0-9]{15,18}$/.test(v)) throw new Error(`Missing or invalid argument "${key}"`);
  return v;
}

export interface HostVisitRow extends HostVisit { stageLabel: string; declined: boolean }

export interface LetterItem {
  visitId: string;
  name: string;
  organization: string;
  visitStart?: string;
  status: LetterStatus;
  statusLabel: string;
  stepIndex: number;
  documentUrl: string;
  /** All VIP contacts of the visit (candidates). */
  addressees: Addressee[];
  /** The proposal: saved on the visit, else the primary VIP, else the first. */
  addressee: Addressee | null;
  concerns: Concern[];
  /** The person above was confirmed as currently in office. */
  confirmed: boolean;
  checkedAt?: string;
}

export interface LetterOverview {
  programId: string;
  /** The program's city is missing or does not match its name. */
  cityProblem: CityProblem | null;
  dateProblem: DateProblem | null;
  topic: string;
  /** Background on the topic for the AI. */
  topicDetails: string;
  /** The org has the field for it. */
  topicDetailsAvailable: boolean;
  /** The program's signers, else the configured defaults (empty = nobody found). */
  signers: Signer[];
  /** The two signers are saved on the program. */
  signersSaved: boolean;
  /** "Object.Field" names the org lacks (the state cannot be saved until deployed). */
  missingFields: string[];
  templateConfigured: boolean;
  folderConfigured: boolean;
  folderName: string;
  sampleTextSet: boolean;
  aiConfigured: boolean;
  aiName: string;
  items: LetterItem[];
}

/** The two signers of all letters of a program: those saved on it, else the configured defaults. */
function resolveSigners(ctx: Ctx, program: ProgramRecord, users: Signer[]): { signers: Signer[]; saved: boolean } {
  const pick = (id?: string): Signer | undefined => (id ? users.find((u) => same15(u.id, id)) : undefined);
  const a = pick(program.letterSigner1), b = pick(program.letterSigner2);
  if (a && b) return { signers: [a, b], saved: true };
  return { signers: defaultSigners(users, [program.letterSigner1 ?? '', program.letterSigner2 ?? ''], ctx.config.invitationLetterSigners), saved: false };
}

function makeItem(visit: HostVisit, record: LetterRecord, vips: Addressee[], now: Date): LetterItem {
  const addressee = proposedAddressee(vips, record.addresseeId) ?? null;
  const confirmed = !!(record.addresseeCheckedAt && record.addresseeId && addressee && same15(record.addresseeId, addressee.id));
  return {
    visitId: visit.id, name: visit.name, organization: visit.organization, visitStart: visit.visitStart,
    status: record.status, statusLabel: statusLabel(record.status), stepIndex: statusStepIndex(record.status),
    documentUrl: record.documentUrl, addressees: vips, addressee,
    concerns: concerns(addressee, vips.length, visit.accountId, now), confirmed, checkedAt: record.addresseeCheckedAt,
  };
}

/** One visit with its program id (the handlers get only the visit id). */
function loadVisit(ctx: Ctx, visitId: string): { visit: HostVisit; programId: string } {
  const rows = ctx.sf.query(`SELECT Id, CampaignId FROM Opportunity WHERE Id = '${ctx.sf.esc(visitId)}' LIMIT 1`);
  const programId = typeof rows[0]?.CampaignId === 'string' ? (rows[0].CampaignId as string) : '';
  if (!rows[0]) throw new AppError('The host visit was not found in the database (it may have been deleted).');
  if (!programId) throw new AppError('This host visit is not linked to a program.');
  const visit = hostVisits(ctx.sf, programId, { extras: false }).find((v) => v.id === visitId);
  if (!visit) throw new AppError('The host visit was not found in the database (it may have been deleted).');
  return { visit, programId };
}

function itemFor(ctx: Ctx, visit: HostVisit): LetterItem {
  const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
  return makeItem(visit, record, letterAddressees(ctx.sf, [visit.id])[visit.id] ?? [], ctx.platform.now());
}

/** The VIP to act on: the one the page picked, else the proposal. */
function chosenAddressee(vips: Addressee[], record: LetterRecord, contactId: string | undefined): Addressee | undefined {
  if (contactId) {
    const a = vips.find((v) => same15(v.id, contactId));
    if (!a) throw new AppError('This contact is not a VIP linked to the visit.');
    return a;
  }
  return proposedAddressee(vips, record.addresseeId);
}

function requireLetter(record: LetterRecord): void {
  if (record.status === 'none' || record.documentUrl === '') throw new AppError('There is no letter for this visit yet. Create it first.');
}

export const hostApi: HandlerMap = {
  // MARK: Host visits

  listHostVisits: (ctx, args): HostVisitRow[] => {
    const programId = sfId(args, 'programId');
    return hostVisits(ctx.sf, programId).map((v) => ({ ...v, stageLabel: stageLabel(ctx.sf, v.stage), declined: isDeclined(ctx.sf, v) }));
  },

  /** Time and meeting address back to the host visit, so the database stays the truth. */
  updateVisitTime: (ctx, args) => {
    updateVisitTime(ctx.sf, sfId(args, 'visitId'), need(args, 'start'), need(args, 'end'), typeof args.location === 'string' ? args.location : '');
    ctx.platform.log('host: visit time updated');
    return { updated: true };
  },

  // MARK: Invitation letters: overview

  letterOverview: (ctx, args): LetterOverview => {
    const programId = sfId(args, 'programId');
    const program = loadProgram(ctx.sf, programId);
    const visits = hostVisits(ctx.sf, programId, { extras: false }).filter((v) => !isDeclined(ctx.sf, v));
    const ids = visits.map((v) => v.id);
    const records = invitationLetters(ctx.sf, ids);
    const vips = letterAddressees(ctx.sf, ids);
    const { signers, saved } = resolveSigners(ctx, program, letterSigners(ctx.sf));
    const now = ctx.platform.now();
    return {
      programId, cityProblem: cityProblem(program.city, program.name), dateProblem: programDateProblem(program, visits, now), topic: program.topic, topicDetails: program.topicDetails ?? '', topicDetailsAvailable: program.topicDetails !== undefined, signers, signersSaved: saved,
      missingFields: missingLetterFields(ctx.sf),
      templateConfigured: ctx.config.invitationLetterTemplateId !== '',
      folderConfigured: !!program.driveFolder,
      folderName: DEFAULT_LETTER_FOLDER,
      sampleTextSet: letterSampleText(ctx.platform).trim() !== '',
      aiConfigured: ctx.ai.isConfigured, aiName: ctx.ai.name,
      items: visits.map((v) => makeItem(v, records[v.id] ?? { status: 'none', documentUrl: '', signingId: '' }, vips[v.id] ?? [], now)),
    };
  },

  /** Active users who can sign, and the signers of the program (or the defaults). */
  listSigners: (ctx, args) => {
    const programId = sfId(args, 'programId');
    const users = letterSigners(ctx.sf);
    const { signers, saved } = resolveSigners(ctx, loadProgram(ctx.sf, programId), users);
    return { users, signers, saved };
  },

  // MARK: 1 Addressee check

  /** Searches the web through the AI: does the addressee still hold the office? */
  checkAddressee: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    const a = chosenAddressee(letterAddressees(ctx.sf, [visit.id])[visit.id] ?? [], record, typeof args.contactId === 'string' ? args.contactId : undefined);
    if (!a) throw new AppError('No VIP contact is linked to this visit.');
    if (!ctx.ai.isConfigured) throw new AppError('No AI key of yours is set up (Settings → My API keys).');
    const today = ctx.platform.now().toISOString().slice(0, 10);
    const check = parseCheck(searchWeb(ctx.platform, ctx.config, checkQuestion(a, visit.organization), today));
    if (!check) throw new AppError(`${ctx.ai.name} gave no usable answer. Check the person yourself.`);
    return {
      contactId: a.id, provider: ctx.ai.name,
      status: check.status, isCurrent: check.isCurrent, explanation: check.explanation, currentHolder: check.currentHolder ?? '', sources: check.sources.slice(0, 5),
      note: check.sources.length > 0 ? 'From a web search. Open the sources before you confirm.'
        : `No web sources: this is only ${ctx.ai.name}'s own knowledge and may be outdated. Check the person yourself before you confirm.`,
    };
  },

  /** A formal greeting for the addressee (AI, else form of address and name). Nothing is saved. */
  suggestGreeting: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    const a = chosenAddressee(letterAddressees(ctx.sf, [visit.id])[visit.id] ?? [], record, typeof args.contactId === 'string' ? args.contactId : undefined);
    if (!a) throw new AppError('No VIP contact is linked to this visit.');
    const fallback = 'It uses the form of address and name on the contact.';
    if (!ctx.ai.isConfigured) return { contactId: a.id, greeting: formalGreeting(a), explanation: fallback };
    const p = greetingPrompt(a, visit.organization, letterSampleText(ctx.platform));
    const s = parseGreeting(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true }), a);
    return s ? { contactId: a.id, ...s } : { contactId: a.id, greeting: formalGreeting(a), explanation: `${ctx.ai.name} gave no usable greeting. ${fallback}` };
  },

  /** Saves the greeting on the visit's VIP contact. */
  saveGreeting: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const a = (letterAddressees(ctx.sf, [visit.id])[visit.id] ?? []).find((v) => same15(v.id, sfId(args, 'contactId')));
    if (!a) throw new AppError('This contact is not a VIP linked to the visit.');
    const greeting = need(args, 'greeting').trim();
    if (greeting === '' || greeting.length > GREETING_LIMIT) throw new AppError(`Enter a greeting of at most ${GREETING_LIMIT} characters.`);
    setContactGreeting(ctx.sf, a.id, greeting);
    return { saved: true };
  },

  /** The user confirmed that the picked VIP currently holds the office: who and when are saved on the visit. */
  confirmAddressee: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    const a = chosenAddressee(letterAddressees(ctx.sf, [visit.id])[visit.id] ?? [], record, typeof args.contactId === 'string' ? args.contactId : undefined);
    if (!a) throw new AppError('No VIP contact is linked to this visit: add the official as contact role with VIP ticked.');
    updateLetter(ctx.sf, visit.id, { letterAddressee: a.id, letterAddresseeChecked: ctx.platform.now().toISOString() });
    ctx.platform.log('host: letter addressee confirmed');
    return itemFor(ctx, visit);
  },

  // MARK: 2 Signers and topic

  saveProgramCity: (ctx, args) => {
    const city = need(args, 'city').trim();
    if (city === '') throw new AppError('Enter the city.');
    setProgramCity(ctx.sf, sfId(args, 'programId'), city);
    return { saved: true };
  },

  saveLetterSigners: (ctx, args) => {
    const programId = sfId(args, 'programId'), s1 = sfId(args, 'signer1Id'), s2 = sfId(args, 'signer2Id');
    if (same15(s1, s2)) throw new AppError('Choose two different signers.');
    setProgramLetterSigners(ctx.sf, programId, [s1, s2]);
    const { signers, saved } = resolveSigners(ctx, loadProgram(ctx.sf, programId), letterSigners(ctx.sf));
    return { signers, saved };
  },

  /** Role and sponsoring organization on the user record (used as default for all letters). */
  saveSignerDetails: (ctx, args) => {
    saveSignerDefaults(ctx.sf, sfId(args, 'userId'), typeof args.role === 'string' ? args.role : '', typeof args.organization === 'string' ? args.organization : '');
    return { saved: true };
  },

  saveProgramTopic: (ctx, args) => {
    const topic = setProgramTopic(ctx.sf, sfId(args, 'programId'), typeof args.topic === 'string' ? args.topic : '');
    if (typeof args.topicDetails !== 'string') return { topic };
    return { topic, topicDetails: setProgramTopicDetails(ctx.sf, sfId(args, 'programId'), args.topicDetails) };
  },

  // MARK: 3 Create the Google Doc

  /**
   * Copies the template into '<tour folder>/Invitation letters' and fills it. Needs a confirmed addressee, the
   * topic and two signers. Idempotent: when the visit already has a letter, that one is returned (unless `recreate`).
   */
  createLetter: (ctx, args) => {
    const { visit, programId } = loadVisit(ctx, sfId(args, 'visitId'));
    const sf = ctx.sf;
    const missing = missingLetterFields(sf);
    if (missing.length > 0) throw new AppError(`Deploy the invitation-letter fields in Salesforce first (missing: ${missing.join(', ')}).`);
    const record = invitationLetters(sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    if (record.status !== 'none' && record.documentUrl !== '' && args.recreate !== true) {
      return { created: false, documentUrl: record.documentUrl, unfilled: [] as string[], warning: '', item: itemFor(ctx, visit) };
    }
    const vips = letterAddressees(sf, [visit.id])[visit.id] ?? [];
    const addressee = proposedAddressee(vips, record.addresseeId);
    if (!addressee || !record.addresseeCheckedAt || !record.addresseeId || !same15(record.addresseeId, addressee.id)) {
      throw new AppError('Confirm the addressee first: it must be the person currently in office.');
    }
    const templateId = googleId(ctx.config.invitationLetterTemplateId);
    if (templateId === '') throw new AppError('No letter template is set up (Settings, Organisation: invitation letter template).');
    const program = loadProgram(sf, programId);
    const tourFolderId = googleId(program.driveFolder ?? '');
    if (tourFolderId === '') throw new AppError('Create the tour folder in Drive first (Setup phase).');
    const cp = cityProblem(program.city, program.name);
    if (cp?.blocking) throw new AppError(cp.message);
    const dp = programDateProblem(program, hostVisits(sf, programId, { extras: false }).filter((v) => !isDeclined(sf, v)), ctx.platform.now());
    if (dp?.blocking) throw new AppError(dp.message);
    if (addressee.greeting.trim() === '') throw new AppError(`${addressee.name} has no greeting: enter or suggest one on the card and save it on the contact.`);
    if (program.topic.trim() === '') throw new AppError("Enter the program's topic first: every letter is written around it.");
    const { signers, saved } = resolveSigners(ctx, program, letterSigners(sf));
    if (signers.length !== 2 || same15(signers[0].id, signers[1].id)) throw new AppError("Choose the program's two signers (different people).");
    if (!saved) setProgramLetterSigners(sf, programId, signers.map((s) => s.id));

    const sample = letterSampleText(ctx.platform).trim();
    const templateText = documentText(ctx.platform, templateId);
    if (sample !== '' && !templateText.includes('{{body}}')) {
      throw new AppError('The template has no {{body}} placeholder: add it where the letter text goes (or clear the sample text in Settings).');
    }
    const address = visit.accountId ? accountPostalAddress(sf, visit.accountId) : '';
    const context = {
      tourName: program.name, city: program.city, tourStart: program.start, tourEnd: program.end, visit, addressee,
      address, signers, body: sample, date: ctx.platform.now(), topic: program.topic.trim(),
      contact: ctx.config.invitationLetterContact.trim(),
    };
    let warning = '';
    let research: Research | null = null;
    const notes = typeof args.notes === 'string' ? args.notes : '';
    if (sample !== '' && ctx.ai.isConfigured) {
      let researchProblem = '';
      try {
        const today = ctx.platform.now().toISOString().slice(0, 10);
        const found = parseResearch(searchWeb(ctx.platform, ctx.config, researchQuestion(addressee, visit.organization, context.topic, program.topicDetails ?? '', sample), today));
        if (found) {
          research = verifyQuotes(found, (url) => {
            try { const r = ctx.platform.http({ url }); return r.status === 200 ? r.body : null; } catch { return null; }
          });
        } else researchProblem = 'The web research found nothing usable.';
      } catch (err) { researchProblem = `Without web research: ${(err as Error).message}`; }
      try {
        const p = bodyPrompt(sample, values(context), notes, program.topicDetails ?? '', researchText(research));
        const body = parseBody(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true }));
        if (body) context.body = body; else warning = `${ctx.ai.name} gave no usable text: the sample text is used; adjust it in Google Docs.`;
      } catch {
        warning = `${ctx.ai.name} could not adapt the text: the sample text is used; adjust it in Google Docs.`;
      }
      if (researchProblem) warning = `${warning} ${researchProblem}`.trim();
    } else if (sample !== '') {
      warning = 'No AI key is set up: the sample text is used as it is; adjust it in Google Docs.';
    }
    if (sample !== '') {
      const w = contactWarning(context.body, sample, context.contact, signers);
      if (w !== '') warning = warning === '' ? w : `${warning} ${w}`;
    }
    if (sample !== '' && unconfirmedQuotes(context.body, research, [sample, context.topic, program.topicDetails ?? '', notes]).length > 0) {
      warning = `The text has a quote without a confirmed source: remove or check it. ${warning}`.trim();
    }
    const name = documentName(addressee, visit.organization === '' ? visit.name : visit.organization);
    const created = createLetterDocument(ctx.platform, {
      templateId, templateText, tourFolderId, folderName: DEFAULT_LETTER_FOLDER, name, values: values(context),
    });
    for (const q of research ? usedQuotes(context.body, research) : []) {
      try { addComment(ctx.platform, created.id, quoteComment(q)); } catch { warning = `${warning} The source of the quote could not be added as a comment.`.trim(); }
    }
    updateLetter(sf, visit.id, { letterStatus: statusSalesforceValue('draft'), letterDocument: Drive.docUrl(created.id), letterSigningId: null });
    ctx.platform.log('host: invitation letter created');
    return { created: true, documentUrl: Drive.docUrl(created.id), unfilled: created.unfilled, warning, research, item: itemFor(ctx, visit) };
  },

  /** Checks the Doc as it is now against the program's data and the web. Nothing is changed. */
  checkLetterFacts: (ctx, args): FactCheck => {
    const { visit, programId } = loadVisit(ctx, sfId(args, 'visitId'));
    const sf = ctx.sf, now = ctx.platform.now();
    const record = invitationLetters(sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    requireLetter(record);
    const addressee = proposedAddressee(letterAddressees(sf, [visit.id])[visit.id] ?? [], record.addresseeId);
    if (!addressee) throw new AppError('No VIP contact is linked to this visit.');
    const program = loadProgram(sf, programId);
    const letter = documentText(ctx.platform, googleId(record.documentUrl));
    const dp = programDateProblem(program, hostVisits(sf, programId, { extras: false }).filter((v) => !isDeclined(sf, v)), now);
    const claims = [
      ...(dp ? [{ text: '', verdict: dp.blocking ? 'wrong' as const : 'unclear' as const, note: dp.message, url: '' }] : []),
      ...(program.start && program.end ? dateClaims(letter, program.start, program.end, visit.visitStart ? dayOf(new Date(visit.visitStart)) : '', dayOf(now)) : []),
    ];
    if (!ctx.ai.isConfigured) return factCheck(claims, [], 'Only the dates were checked: no AI key is set up.');
    const { signers } = resolveSigners(ctx, program, letterSigners(sf));
    const facts = values({
      tourName: program.name, city: program.city, tourStart: program.start, tourEnd: program.end, visit, addressee,
      address: visit.accountId ? accountPostalAddress(sf, visit.accountId) : '', signers, body: '', date: now, topic: program.topic.trim(),
      contact: ctx.config.invitationLetterContact.trim(),
    });
    try {
      const found = parseFactCheck(searchWeb(ctx.platform, ctx.config, factCheckQuestion(letter, facts), now.toISOString().slice(0, 10)), letter);
      return found ? factCheck([...claims, ...found.claims], found.sources) : factCheck(claims, [], `Only the dates were checked: ${ctx.ai.name} gave no usable answer.`);
    } catch (err) {
      return factCheck(claims, [], `Only the dates were checked: ${(err as Error).message}`);
    }
  },

  // MARK: 4 Review and accept

  /** draft / inReview / accepted. Sending for signature is not here: it stays in the desktop app. */
  setLetterStatus: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const target = need(args, 'status') as LetterStatus;
    if (!['draft', 'inReview', 'accepted'].includes(target)) throw new AppError('This status is set in the desktop app.');
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    requireLetter(record);
    if (record.status === 'signed') throw new AppError('The letter is already signed.');
    if (target === 'accepted' && record.status === 'sentForSignature') throw new AppError('The letter is already out for signature.');
    updateLetter(ctx.sf, visit.id, target === 'draft'
      ? { letterStatus: statusSalesforceValue('draft'), letterSigningId: null }
      : { letterStatus: statusSalesforceValue(target) });
    if (target === 'draft') {
      try { cancelApproval(ctx.platform, googleId(record.documentUrl)); } catch { /* the letter is a draft again either way */ }
    }
    return itemFor(ctx, visit);
  },

  /** Shares the Doc with both signers (Google emails them the link), then the letter is "in review". */
  requestLetterReview: (ctx, args) => {
    const { visit, programId } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id] ?? { status: 'none' as const, documentUrl: '', signingId: '' };
    requireLetter(record);
    if (record.status !== 'draft') throw new AppError('Only a draft can be sent for review.');
    const program = loadProgram(ctx.sf, programId);
    const { signers } = resolveSigners(ctx, program, letterSigners(ctx.sf));
    if (signers.length !== 2 || signers.some((s) => s.email === '')) throw new AppError('Choose two signers with an email address first.');
    const doc = googleId(record.documentUrl);
    let canApprove = false;
    try { canApprove = canRequestApproval(ctx.platform, doc); } catch { /* then without the approval */ }
    const message = reviewMessage(visit.organization || visit.name, program.name, canApprove);
    const sent: string[] = [], owners: string[] = [];
    for (const s of signers) {
      try {
        (shareForReview(ctx.platform, doc, s.email, message) ? sent : owners).push(s.name);
      } catch (err) {
        const before = sent.length ? ` ${sent.join(' and ')} already got the email.` : '';
        throw new AppError(`The letter could not be shared with ${s.name} (${s.email}): ${(err as Error).message}${before} The letter is still a draft.`);
      }
    }
    let note = 'Google does not offer approvals for this Doc, so ask for a yes by comment.';
    if (canApprove) {
      try { requestApproval(ctx.platform, doc, signers.map((s) => s.email), message); note = 'Approval requested from both.'; }
      catch (err) { note = `The approval could not be requested: ${(err as Error).message}`; }
    }
    updateLetter(ctx.sf, visit.id, { letterStatus: statusSalesforceValue('inReview') });
    ctx.platform.log('host: letter shared for review');
    return { sent, owners, note };
  },

  /** Open review comments of the letter's Doc (shown before accepting). */
  letterComments: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id];
    if (!record) throw new AppError('There is no letter for this visit yet.');
    requireLetter(record);
    const doc = googleId(record.documentUrl);
    return { comments: openComments(ctx.platform, doc), approval: approval(ctx.platform, doc) };
  },

  /** After the signed letter went out: the visit's stage becomes "letter sent". */
  markLetterSent: (ctx, args) => {
    const { visit } = loadVisit(ctx, sfId(args, 'visitId'));
    const record = invitationLetters(ctx.sf, [visit.id])[visit.id];
    if (record?.status !== 'signed') throw new AppError('Mark the letter as sent once it is signed.');
    setStage(ctx.sf, visit.id, ctx.sf.mapping.get('hostVisit.stageLetterSent'));
    return { stage: ctx.sf.mapping.get('hostVisit.stageLetterSent') };
  },
};
