import { AppError } from '../platform';
import { googleId } from '../core/config';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';
import type { ProgramRecord } from '../core/types';
import { formatIso, isConfirmed } from '../core/agendaFromVisits';
import { INTERNAL_BANNER, parseDraft, parseForm, parseResponses, quotedIds, reportFacts, reportPrompt, internalReportPrompt, revisionPrompt, sources as buildSources, styleFindings, summarize, RESPONDENT_EMAIL_KEY } from '../core/feedback';
import type { Draft, Facts, FeedbackForm, ParsedResponse, Quote, Source, Summary } from '../core/feedback';
import { APP_FOOTER, blocks, fillRequests, internalReportHTML, placeholderValues, plainText, reportHTML } from '../core/reportDocument';
import type { RGB } from '../core/reportDocument';
import { PHOTOS_HEADING, PREVIEWS_FOLDER, candidates, choices, dateFromName, insertRequests, photoPrompt, photoToken, removeMarkerRequests } from '../core/reportPhotos';
import type { Candidate } from '../core/reportPhotos';
import { docUrl, feedbackFormName, formEditUrl, internalReportName, internalReportSourcesName, reportName, whatsappPhotosFolderName } from '../core/driveStructure';
import { Drive, MIME } from '../services/drive';
import { GoogleForms, formValues, planFormFill } from '../services/googleForms';
import { GoogleDocs } from '../services/googleDocsReport';
import { docsImageInserter } from '../services/gasFacades';
import { attendeeCount, attendeeNamesByEmail } from '../services/googleCalendar';
import { loadProgram, setProgramLink } from '../services/salesforceProgram';
import type { ProgramLinkKey } from '../services/salesforceProgram';
import { friendly, timeZoneOf, tourContext } from './agendaApi';
import type { TourContext } from './agendaApi';

/** Feedback form, reading the feedback, the two report drafts with photos, and the photo status. */

const GREEN: RGB = { red: 0.11, green: 0.37, blue: 0.13 };
const RED: RGB = { red: 0.72, green: 0.11, blue: 0.11 };
/** Width of a report photo in the Doc, in points. */
const PHOTO_WIDTH_PT = 420;

type Json = Record<string, any>;

function programFolder(program: ProgramRecord): string {
  const id = googleId(program.driveFolder ?? '');
  if (id === '') throw new AppError('Create the tour folder in Drive first (Setup phase).');
  return id;
}

const formIdOf = (program: ProgramRecord): string => googleId(program.feedbackForm ?? '');

// MARK: Feedback form

function fillForm(ctx: Ctx, t: TourContext, formId: string): { filled: string[]; waiting: string[]; changed: boolean } {
  const forms = new GoogleForms(ctx.platform);
  if (forms.responses(formId).length > 0) throw new AppError('The form already has responses: change it by hand in Google Forms.');
  const form = forms.get(formId);
  let template: Json | undefined;
  if (ctx.config.feedbackFormTemplateId) { try { template = forms.get(googleId(ctx.config.feedbackFormTemplateId)); } catch { template = undefined; } }
  const visits = t.visits.filter((v) => isConfirmed(v, t.stages)).sort((a, b) => (a.visitStart ? Date.parse(a.visitStart) : Infinity) - (b.visitStart ? Date.parse(b.visitStart) : Infinity))
    .map((v) => ({ name: v.organization === '' ? v.name : v.organization, date: v.visitStart }));
  const sessions = t.agenda.filter((i) => i.publicItem && i.kind !== 'Host visit').map((i) => ({ title: i.title, date: i.start }));
  const plan = planFormFill(form, template, formValues(t.program.name, t.program.city, t.program.start, t.program.end, visits, sessions, t.tz));
  forms.update(formId, plan.requests);
  return { filled: plan.filled, waiting: plan.waiting, changed: plan.requests.length > 0 };
}

interface Loaded { form: FeedbackForm; responses: ParsedResponse[]; summary: Summary }

function loadSummary(ctx: Ctx, programId: string, formId: string): Loaded {
  const forms = new GoogleForms(ctx.platform);
  let form: FeedbackForm, responses: ParsedResponse[];
  try {
    form = parseForm(forms.get(formId));
    responses = parseResponses(forms.responses(formId));
  } catch (e) { throw friendly(e, 'Google Forms'); }
  // forms that collect emails instead of asking the name: attribute quotes to the attendee with that email
  const names = responses.some((r) => r[RESPONDENT_EMAIL_KEY]) ? attendeeNamesByEmail(ctx.sf, programId) : {};
  return { form, responses, summary: summarize(form, responses, ctx.config.feedbackConsentKeywords, names) };
}

// MARK: Reports

/** One editing pass when the draft uses words the reviewers rejected: the AI rewrites only those sentences. Used only if it
 * keeps every quote marker; what is left is named in the note. */
function polished(ctx: Ctx, draft: Draft): { draft: Draft; note: string } {
  const findings = styleFindings(draft);
  if (findings.length === 0) return { draft, note: '' };
  const r = revisionPrompt(draft, findings);
  let revised: Draft | null = null;
  try { revised = parseDraft(ctx.ai.generate({ system: r.system, prompt: r.prompt, json: true })); } catch { revised = null; }
  const same = (a: Set<string>, b: Set<string>) => a.size === b.size && [...a].every((x) => b.has(x));
  if (!revised || revised.sections.length === 0 || !same(quotedIds(revised), quotedIds(draft))) return { draft, note: ' · wording to check: ' + findings.join(', ') };
  revised.highlightQuotes = draft.highlightQuotes;   // the editing pass never changes the choice of quotes
  const left = styleFindings(revised);
  return { draft: revised, note: left.length === 0 ? '' : ' · wording to check: ' + left.join(', ') };
}

/** A report as a copy of the report template (configuration `reportTemplateId`) filled with the draft; without a template,
 * the HTML version becomes a plain Google Doc. Returns the document id. */
function createReportDocument(ctx: Ctx, folderId: string, name: string, draft: Draft, quotes: Quote[], sourceList: Source[], classification: string,
  color: RGB, highlightsHeading: string, facts: Facts, photosMarker: boolean, html: () => string): string {
  const docs = new GoogleDocs(ctx.platform), drive = new Drive(ctx.platform);
  const template = googleId(ctx.config.reportTemplateId);
  if (template === '') return docs.createFromHtml(name, html(), folderId).id;
  const doc = drive.copy(template, name, folderId).id;
  const structure = docs.get(doc);
  const list = blocks(draft, quotes, highlightsHeading, classification, plainText(structure), sourceList, photosMarker);
  const values = placeholderValues(draft, quotes, classification, facts, ctx.platform.now().toISOString());
  docs.batchUpdate(doc, fillRequests(structure, list, values, color, APP_FOOTER));
  return doc;
}

interface PhotoFolders { photos: string; previews: string }

function findPhotoFolders(drive: Drive, program: ProgramRecord): PhotoFolders | { missing: string } {
  const folder = googleId(program.driveFolder ?? '');
  if (folder === '') return { missing: 'no tour folder' };
  const photos = drive.findChild(folder, whatsappPhotosFolderName(program.name), MIME.folder);
  if (!photos) return { missing: `the folder "${whatsappPhotosFolderName(program.name)}" does not exist yet` };
  const previews = drive.findChild(photos.id, PREVIEWS_FOLDER, MIME.folder);
  if (!previews) return { missing: 'the desktop app has not created the previews yet' };
  return { photos: photos.id, previews: previews.id };
}

/** Lets the AI pick 3 to 5 photos from the previews and inserts the originals into the report. Never fails the report;
 * returns a note for the status line. */
function addReportPhotos(ctx: Ctx, t: TourContext, docId: string, facts: Facts, publication: boolean): string {
  const docs = new GoogleDocs(ctx.platform), drive = new Drive(ctx.platform);
  const removeMarker = () => { try { docs.batchUpdate(docId, removeMarkerRequests(docs.get(docId))); } catch { /* the marker may stay */ } };
  try {
    const where = findPhotoFolders(drive, t.program);
    if ('missing' in where) { removeMarker(); return ` · no photos (${where.missing})`; }
    const previews = drive.children(where.previews);
    const cands = candidates(previews.map((f) => ({ id: f.id, name: f.name, mimeType: f.mimeType })), t.program.start, t.program.end, ctx.config.reportPhotoCandidates);
    if (cands.length === 0) { removeMarker(); return ' · no photos (the previews folder is empty)'; }
    // the AI looks at the previews only
    const images: { mimeType: string; base64: string }[] = [], shown: Candidate[] = [];
    for (const c of cands) {
      try { images.push({ mimeType: previews.find((f) => f.id === c.fileId)?.mimeType || 'image/jpeg', base64: drive.downloadBase64(c.fileId) }); shown.push(c); } catch { /* skip an unreadable preview */ }
    }
    if (shown.length === 0) { removeMarker(); return ' · no photos (the previews could not be read)'; }
    const p = photoPrompt(shown, facts, publication);
    const chosen = choices(ctx.ai.generate({ system: p.system, prompt: p.prompt, images, json: true }), shown);
    if (chosen.length === 0) { removeMarker(); return ' · no photos chosen'; }
    // the originals, found by the preview's file name; a preview without its original is skipped
    const slots: { token: string; fileId: string; widthPt: number }[] = [];
    const captions: string[] = [];
    for (const c of chosen) {
      const original = drive.children(where.photos, `name = '${Drive.q(c.photo.name)}' and mimeType contains 'image/'`)[0];
      if (!original) continue;
      slots.push({ token: photoToken(slots.length), fileId: original.id, widthPt: PHOTO_WIDTH_PT });
      captions.push(c.caption);
    }
    if (slots.length === 0) { removeMarker(); return ' · no photos (the originals of the chosen previews were not found)'; }
    docs.batchUpdate(docId, insertRequests(docs.get(docId), captions, PHOTOS_HEADING));
    const r = docsImageInserter().insertImages(docId, slots);
    ctx.platform.log(`report photos: ${r.inserted} inserted, ${r.failed} failed`);
    return ` · ${r.inserted} photo${r.inserted === 1 ? '' : 's'} added` + (r.failed > 0 ? ` (${r.failed} could not be inserted)` : '') + (publication ? ' (check that the people shown agree before publishing)' : '');
  } catch (e) {
    removeMarker();
    return ` · photos not added (${friendly(e, 'Photos').message})`;
  }
}

/** Renames an earlier version of a report so the new one can take its place. */
function keepPrevious(drive: Drive, ctx: Ctx, tz: string, previousId: string, newId: string, name: string): void {
  if (previousId === '' || previousId === newId) return;
  try { drive.rename(previousId, `${name} – previous version ${formatIso(ctx.platform.now().toISOString(), tz, 'd MMM yyyy, HH:mm')}`); } catch { /* gone or not ours to rename */ }
}

function draftReportFor(ctx: Ctx, programId: string, internal: boolean): unknown {
  const t = tourContext(ctx, programId);
  const folder = programFolder(t.program);
  const formId = formIdOf(t.program);
  if (internal && formId === '') throw new AppError("The internal report needs the tour's feedback form.");
  if (!ctx.ai.isConfigured) throw new AppError(`No ${ctx.ai.name} API key is set up for you (Settings → My API keys).`);
  const summary = formId === '' ? undefined : loadSummary(ctx, programId, formId).summary;
  if (internal && (!summary || summary.responseCount === 0)) throw new AppError('The feedback form has no responses yet.');
  // facts: only visits that are Closed Won in the database (loaded fresh above)
  const checked = reportFacts(t.tour, t.visits, attendeeCount(ctx.sf, programId), t.stages, t.tz);
  const facts = checked.facts;
  let note = checked.excluded.length === 0 ? '' : ' · left out (not Closed Won): ' + checked.excluded.join(', ');
  const noSpeakers = facts.visits.filter((v) => v.speakers.length === 0).map((v) => v.organization);
  if (noSpeakers.length > 0) note += ' · no speakers in the database for: ' + noSpeakers.join(', ') + ' (add them as contact roles with name and title)';

  const p = internal ? internalReportPrompt(facts, summary!) : reportPrompt(facts, summary);
  const first = parseDraft(ctx.ai.generate({ system: p.system, prompt: p.prompt, json: true }));
  if (!first) throw new AppError('The AI did not return a usable report: please try again.');
  const pol = polished(ctx, first);
  const draft = pol.draft;
  note += pol.note;

  const drive = new Drive(ctx.platform);
  const quotes = internal ? [...summary!.quotes, ...summary!.answers] : summary?.quotes ?? [];
  const name = internal ? internalReportName(t.program.name) : reportName(t.program.name);
  const previous = googleId((internal ? t.program.reportInternal : t.program.reportExternal) ?? '');
  const doc = createReportDocument(ctx, folder, name, draft, quotes, [], internal ? INTERNAL_BANNER : '', internal ? RED : GREEN,
    internal ? 'Selected voices' : 'Voices from the participants', facts, true,
    () => (internal ? internalReportHTML(draft, summary!, facts) : reportHTML(draft, summary)));
  if (doc === '') throw new AppError('Google Drive did not return the report document.');
  keepPrevious(drive, ctx, t.tz, previous, doc, name);

  // internal: a copy with the sources as endnotes, for checking (not linked on the program, no photos)
  let sourcesUrl = '';
  if (internal) {
    try {
      const sName = internalReportSourcesName(t.program.name);
      const before = drive.findChild(folder, sName, MIME.doc)?.id ?? '';
      const copy = createReportDocument(ctx, folder, sName, draft, quotes, buildSources(facts, summary, true), INTERNAL_BANNER, RED, 'Selected voices', facts, false,
        () => internalReportHTML(draft, summary!, facts, true));
      keepPrevious(drive, ctx, t.tz, before, copy, sName);
      sourcesUrl = docUrl(copy);
    } catch (e) { note += ` · copy with sources not saved: ${friendly(e, 'Report').message}`; }
  }
  const photoNote = addReportPhotos(ctx, t, doc, facts, !internal);

  // link it on the program so the whole team finds it (skipped if the field is not deployed yet)
  let linked = true;
  try { setProgramLink(ctx.sf, programId, (internal ? 'reportInternal' : 'reportExternal') as ProgramLinkKey, docUrl(doc)); }
  catch (e) { linked = false; note += ` · not linked in the database: ${friendly(e, 'Salesforce').message}`; }
  ctx.platform.log(`${internal ? 'draftInternalReport' : 'draftReport'}: done`);
  return { url: docUrl(doc), sourcesUrl, linked, note: (note + photoNote).replace(/^ · /, ''), internal };
}

export const feedbackApi: HandlerMap = {
  /** What the cards need to know: the links saved on the program and whether the templates are set up. Salesforce only. */
  feedbackFormInfo: (ctx, args) => {
    const program = loadProgram(ctx.sf, need(args, 'programId'));
    const formId = formIdOf(program);
    return {
      hasForm: formId !== '', formUrl: formId === '' ? '' : formEditUrl(formId),
      responsesUrl: program.feedbackResponses ?? '', reportExternal: program.reportExternal ?? '', reportInternal: program.reportInternal ?? '',
      hasFolder: googleId(program.driveFolder ?? '') !== '',
      templateConfigured: ctx.config.feedbackFormTemplateId !== '', reportTemplateConfigured: ctx.config.reportTemplateId !== '',
      aiConfigured: ctx.ai.isConfigured, aiName: ctx.ai.name,
    };
  },

  /** Copies the feedback form template into the tour folder, titles and publishes it, fills the tour in and links it on the
   * program. An existing form is kept (one form per tour). */
  createFeedbackForm: (ctx, args) => {
    const programId = need(args, 'programId');
    const program = loadProgram(ctx.sf, programId);
    const folder = programFolder(program);
    const existing = formIdOf(program);
    if (existing !== '') return { created: false, url: formEditUrl(existing), formId: existing, filled: [], waiting: [] };
    if (!ctx.config.feedbackFormTemplateId) throw new AppError('No feedback form template is set up (Settings → Organisation).');
    const forms = new GoogleForms(ctx.platform), drive = new Drive(ctx.platform);
    try {
      const copy = drive.copy(googleId(ctx.config.feedbackFormTemplateId), feedbackFormName(program.name), folder).id;
      // the template's own title is kept when it has placeholders ({{tour}}, {{city}} …); they are filled below
      let templateTitle = '';
      try { templateTitle = String(forms.get(copy).info?.title ?? ''); } catch { /* the title stays */ }
      forms.prepare(copy, templateTitle.includes('{{') ? null : `Feedback: ${program.name}`);
      let filled: string[] = [], waiting: string[] = [];
      try { const r = fillForm(ctx, tourContext(ctx, programId), copy); filled = r.filled; waiting = r.waiting; } catch (e) { waiting = [friendly(e, 'Form').message]; }
      setProgramLink(ctx.sf, programId, 'feedbackForm', formEditUrl(copy));
      return { created: true, url: formEditUrl(copy), formId: copy, filled, waiting };
    } catch (e) { throw friendly(e, 'Google Forms'); }
  },

  /** Refreshes the tour's details in the form (placeholders, one row or question per visit): only while it has no responses. */
  fillFeedbackForm: (ctx, args) => {
    const programId = need(args, 'programId');
    const t = tourContext(ctx, programId);
    const formId = formIdOf(t.program);
    if (formId === '') throw new AppError('This tour has no feedback form yet.');
    try { const r = fillForm(ctx, t, formId); return { filled: r.filled, waiting: r.waiting, nothingToFill: !r.changed && r.waiting.length === 0 }; }
    catch (e) { throw friendly(e, 'Google Forms'); }
  },

  /** Reads the form and its responses and summarises them: ratings, choices and only the quotes respondents agreed to (names only
   * with consent). */
  loadFeedback: (ctx, args) => {
    const programId = need(args, 'programId');
    const program = loadProgram(ctx.sf, programId);
    const formId = formIdOf(program);
    if (formId === '') throw new AppError('This tour has no feedback form yet.');
    const { form, summary } = loadSummary(ctx, programId, formId);
    return {
      formUrl: formEditUrl(formId), responderUrl: form.responderURL, title: form.title,
      responseCount: summary.responseCount, consented: summary.consented, named: summary.named,
      consentQuestion: summary.roles.consent?.title ?? summary.roles.publishQuote?.title ?? '',
      ratings: summary.ratings, choices: summary.choices,
      quotes: summary.quotes.map((q) => ({ id: q.id, text: q.text, attribution: q.attribution ?? '', question: q.question })),
      answerCount: summary.answers.length,
    };
  },

  draftReport: (ctx, args) => draftReportFor(ctx, need(args, 'programId'), false),

  draftInternalReport: (ctx, args) => draftReportFor(ctx, need(args, 'programId'), true),

  /** How many report photo previews the desktop app has prepared and when the newest photo arrived. */
  photoStatus: (ctx, args) => {
    const program = loadProgram(ctx.sf, need(args, 'programId'));
    const drive = new Drive(ctx.platform);
    const tz = timeZoneOf(ctx);
    const where = findPhotoFolders(drive, program);
    if ('missing' in where) return { available: false, previews: 0, newestArrival: null, newestTaken: null, message: `No photos for the reports yet: ${where.missing}.` };
    const files = drive.children(where.previews).filter((f) => (f.mimeType ?? '').startsWith('image/'));
    const arrival = files.map((f) => f.modifiedTime).filter((x): x is string => !!x).sort().pop() ?? null;
    const taken = files.map((f) => dateFromName(f.name)).filter((x): x is string => !!x).sort().pop() ?? null;
    const when = arrival ? formatIso(arrival, tz, 'd MMM yyyy, HH:mm') : '';
    return {
      available: files.length > 0, previews: files.length, newestArrival: arrival, newestTaken: taken,
      message: files.length === 0 ? 'The previews folder is empty: the desktop app creates the previews while it syncs the WhatsApp photos.'
        : `${files.length} preview${files.length === 1 ? '' : 's'}; the newest photo arrived ${when}.`,
    };
  },
};

