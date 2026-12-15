import { AppError, HttpError } from '../platform';
import { googleId } from '../core/config';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';
import type { AgendaItem, HostVisit, ProgramRecord } from '../core/types';
import { DEFAULT_TIME_ZONE, dayOf, formatIso, isDeclined, mergeAgenda, visitsWithoutTime } from '../core/agendaFromVisits';
import type { MergeResult, VisitStages } from '../core/agendaFromVisits';
import { fillSlideRequests, slideEntries } from '../core/agendaSlides';
import type { SlideTour } from '../core/agendaSlides';
import { agendaName, slidesUrl } from '../core/driveStructure';
import { Drive } from '../services/drive';
import { GoogleCalendar, deleteSalesforceEvents, eventKey, loadHostVisits, upsertSalesforceEvent } from '../services/googleCalendar';
import { GoogleSlides } from '../services/googleSlides';
import { loadProgram, setProgramLink } from '../services/salesforceProgram';

/** Agenda from the host visits, calendar sync (Google Calendar and Salesforce Events), agenda slides, today's plan. */

export const timeZoneOf = (ctx: Ctx): string => ctx.platform.scriptProps.get('timeZone') || DEFAULT_TIME_ZONE;

export const stagesOf = (ctx: Ctx): VisitStages => ({ confirmed: ctx.mapping.get('hostVisit.stageConfirmed'), declined: ctx.mapping.get('hostVisit.stageDeclined') });

/** A problem from a Google or Salesforce service as a message the user can read. */
export function friendly(e: unknown, what: string): Error {
  if (e instanceof AppError) return e;
  if (e instanceof HttpError) return new AppError(`${what}: ${e.detail}`);
  return e as Error;
}

export interface TourContext {
  program: ProgramRecord;
  visits: HostVisit[];
  merged: MergeResult;
  agenda: AgendaItem[];
  tz: string;
  stages: VisitStages;
  tour: SlideTour;
}

/** The program, its host visits and the agenda derived from them (nothing is stored: Salesforce is the memory). */
export function tourContext(ctx: Ctx, programId: string): TourContext {
  const tz = timeZoneOf(ctx), stages = stagesOf(ctx);
  const program = loadProgram(ctx.sf, programId);
  const visits = loadHostVisits(ctx.sf, programId);
  const merged = mergeAgenda([], visits, program.city, stages, tz);
  return { program, visits, merged, agenda: merged.agenda, tz, stages, tour: { name: program.name, city: program.city, start: program.start, end: program.end, agenda: merged.agenda } };
}

const planLine = (i: AgendaItem, tz: string): string =>
  `• ${formatIso(i.start, tz, 'HH:mm')} ${i.title}${i.location ? ` – ${i.location}` : ''}${i.tentative ? ' (tentative)' : ''}`;

export const agendaApi: HandlerMap = {
  /** The agenda as the desktop app derives it: every host visit with a time that is not declined (unconfirmed = tentative). */
  agendaItems: (ctx, args) => {
    const t = tourContext(ctx, need(args, 'programId'));
    return {
      programName: t.program.name, city: t.program.city, start: t.program.start, end: t.program.end, timeZone: t.tz,
      items: t.agenda, visitsWithoutTime: visitsWithoutTime(t.visits, t.stages),
      agendaUrl: t.program.agendaDocument ?? '',
    };
  },

  /** Creates or updates the Google Calendar events and the Salesforce Events of the agenda and removes those of visits that
   * were declined or lost their time. Guests: `calendarGuests` of the configuration. */
  syncCalendar: (ctx, args) => {
    const programId = need(args, 'programId');
    const calendarId = typeof args?.calendarId === 'string' && args.calendarId !== '' ? args.calendarId : 'primary';
    const t = tourContext(ctx, programId);
    const cal = new GoogleCalendar(ctx.platform);
    const errors: string[] = [];
    let calendarName = calendarId;
    try { calendarName = cal.calendarInfo(calendarId).summary; } catch (e) { throw friendly(e, 'Google Calendar'); }
    // Google Calendar: update by key, create the rest, remove events of entries that are gone
    const known = new Map(cal.listProgramEvents(calendarId, programId).map((x) => [x.key, x.id] as const));
    const keys = new Set<string>();
    let googleDone = 0, googleRemoved = 0;
    for (const item of t.agenda) {
      keys.add(eventKey(item));
      try {
        cal.upsertEvent(calendarId, { ...item, googleEventId: known.get(eventKey(item)) }, t.program.name, ctx.config.calendarGuests, t.tz, programId);
        googleDone += 1;
      } catch (e) { errors.push(`Google Calendar: ${friendly(e, 'Google Calendar').message}`); }
    }
    for (const [key, id] of known) {
      if (keys.has(key)) continue;
      try { cal.deleteEvent(calendarId, id); googleRemoved += 1; } catch (e) { errors.push(`Google Calendar: ${friendly(e, 'Google Calendar').message}`); }
    }
    // Salesforce Events (on the visit)
    let sfDone = 0, sfRemoved = 0;
    for (const item of t.agenda) {
      try { upsertSalesforceEvent(ctx.sf, item, item.opportunityId ?? programId, t.program.name); sfDone += 1; }
      catch (e) { errors.push(`Salesforce: ${friendly(e, 'Salesforce').message}`); }
    }
    for (const v of t.visits) {
      if (!isDeclined(v, t.stages) && v.visitStart) continue;
      try { sfRemoved += deleteSalesforceEvents(ctx.sf, v.id, t.program.name); } catch (e) { errors.push(`Salesforce: ${friendly(e, 'Salesforce').message}`); }
    }
    ctx.platform.log(`syncCalendar: ${googleDone} calendar entries, ${sfDone} Salesforce events, ${errors.length} errors`);
    return {
      calendar: calendarName, google: { updated: googleDone, removed: googleRemoved }, salesforce: { updated: sfDone, removed: sfRemoved },
      errors: [...new Set(errors)].slice(0, 5),
    };
  },

  /** A fresh copy of the agenda template in the tour folder, filled with the public agenda entries. The previous agenda is kept,
   * renamed "… – previous version", and the program links to the new one. */
  generateAgendaSlides: (ctx, args) => {
    const programId = need(args, 'programId');
    const t = tourContext(ctx, programId);
    const folder = googleId(t.program.driveFolder ?? '');
    if (folder === '') throw new AppError('Create the tour folder in Drive first (Setup phase).');
    if (!ctx.config.agendaTemplateId) throw new AppError('No agenda template is set up (Settings → Organisation).');
    const templateId = googleId(ctx.config.agendaTemplateId);
    const slides = new GoogleSlides(ctx.platform), drive = new Drive(ctx.platform);
    const entries = slideEntries(t.agenda, t.tz);
    // check the template before copying anything
    const layout = fillSlideRequests(slides.get(templateId), t.tour, t.tz).layout;
    if (layout === '') {
      throw new AppError('The agenda template has neither an agenda box ({{agenda.time}} {{agenda.title}}) nor an entry slide ({{title}}): see the README for the placeholders.');
    }
    // a one-page agenda can show the days without entries; an entry-slide agenda needs entries
    if (entries.length === 0 && layout !== 'agenda box') throw new AppError('The agenda has no public entries yet: add the confirmed visits first (Host Outreach).');
    const name = agendaName(t.program.name);
    const previous = googleId(t.program.agendaDocument ?? '');
    const copy = drive.copy(templateId, name, folder);
    slides.batchUpdate(copy.id, fillSlideRequests(slides.get(copy.id), t.tour, t.tz).requests);
    if (previous !== '' && previous !== copy.id) {
      try { drive.rename(previous, `${name} – previous version ${formatIso(ctx.platform.now().toISOString(), t.tz, 'd MMM yyyy, HH:mm')}`); } catch { /* the old file may be gone */ }
    }
    setProgramLink(ctx.sf, programId, 'agendaDocument', slidesUrl(copy.id));
    ctx.platform.log(`generateAgendaSlides: ${entries.length} entries, layout ${layout}`);
    return { url: slidesUrl(copy.id), entries: entries.length, layout };
  },

  /** Today's agenda as plain text for the team chat (`postToTeam({text})` posts it). `day` ("YYYY-MM-DD") is for testing. */
  todaysPlan: (ctx, args) => {
    const t = tourContext(ctx, need(args, 'programId'));
    const day = typeof args?.day === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(args.day) ? args.day : dayOf(ctx.platform.now().toISOString(), t.tz);
    const today = t.agenda.filter((i) => dayOf(i.start, t.tz) === day);
    if (today.length === 0) return { text: '', count: 0, day };
    return { text: `*${t.program.name} – today*\n` + today.map((i) => planLine(i, t.tz)).join('\n'), count: today.length, day };
  },
};
