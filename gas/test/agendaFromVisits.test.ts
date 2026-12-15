import { describe, expect, it } from 'vitest';
import type { AgendaItem, HostVisit } from '../src/core/types';
import { agendaKind, agendaTitle, dayOf, formatIso, mergeAgenda, normalizeIso, wallToIso } from '../src/core/agendaFromVisits';
import { agendaBoxIn, fillSlideRequests, slideEntries, slideGlobals } from '../src/core/agendaSlides';
import type { SlideTour } from '../src/core/agendaSlides';

const TZ = 'Europe/Luxembourg';
const stages = { confirmed: 'Closed Won', declined: 'Closed Lost' };
const at = (s: string): string => wallToIso(s.slice(0, 10), s.slice(11), TZ);

function visit(id: string, name: string, org: string, start: string | undefined, stage = 'Qualification'): HostVisit {
  return { id, name, stage, organization: org, visitStart: start ? at(start) : undefined, recipientName: '', recipientEmail: '', recipientGreeting: '', location: 'Example Street 1, Luxembourg', speakers: [], documents: [] };
}

describe('time zone helpers', () => {
  it('converts wall-clock time to an instant and back, across daylight saving', () => {
    expect(wallToIso('2027-04-13', '07:40', TZ)).toBe('2027-04-13T05:40:00Z');
    expect(wallToIso('2027-01-13', '07:40', TZ)).toBe('2027-01-13T06:40:00Z');
    expect(dayOf('2027-04-13T22:30:00Z', TZ)).toBe('2027-04-14');
    expect(formatIso('2027-04-13T05:40:00Z', TZ, 'EEEE, d MMMM yyyy HH:mm')).toBe('Tuesday, 13 April 2027 07:40');
  });
  it('reads Salesforce date-times', () => {
    expect(normalizeIso('2027-04-13T05:40:00.000+0000')).toBe('2027-04-13T05:40:00Z');
    expect(normalizeIso('')).toBeUndefined();
  });
});

describe('agenda from host visits (port of AgendaFromVisitsTests)', () => {
  it('derives titles and kinds', () => {
    expect(agendaTitle(visit('1', 'Joint dinner Amore Past Club, Luxembourg, 2027', 'Amore Past Club', undefined), 'Luxembourg')).toBe('Joint dinner Amore Past Club');
    expect(agendaTitle(visit('2', 'European Investment Bank, Luxembourg, 2027', 'European Investment Bank', undefined), 'Luxembourg')).toBe('European Investment Bank');
    expect(agendaTitle(visit('3', 'Deutsche Botschaft Brüssel 2026', 'Deutsche Botschaft Brüssel', undefined), 'Brussels')).toBe('Deutsche Botschaft Brüssel');
    expect(agendaKind('Joint dinner Amore Past Club')).toBe('Restaurant');
    expect(agendaKind('Stammtisch with local US alumni Partigiano')).toBe('Restaurant');
    expect(agendaKind('Guided tour')).toBe('City tour');
    expect(agendaKind('Kickoff meeting')).toBe('Team meeting');
    expect(agendaKind('Court of Justice')).toBe('Host visit');
  });

  it('turns visits into linked entries and follows the database', () => {
    const visits = [
      visit('A', 'Court of Justice, Luxembourg, 2027', 'Example Court', '2027-04-13 07:40'),
      visit('B', 'Eurostat, Luxembourg, 2027', 'Example Statistics', '2027-04-14 10:00', 'Closed Won'),
      visit('C', 'Embassy of Hungary, Luxembourg, 2027', 'Embassy', '2027-04-12 17:00', 'Closed Lost'),
      visit('D', 'Europa Experience, Luxembourg, 2027', 'Example Centre', undefined),
    ];
    let r = mergeAgenda([], visits, 'Luxembourg', stages, TZ);
    expect(r.agenda.map((a) => a.title)).toEqual(['Court of Justice', 'Eurostat']);   // declined and time-less left out
    expect(r.agenda.map((a) => a.tentative)).toEqual([true, false]);
    expect(r.agenda.map((a) => a.opportunityId)).toEqual(['A', 'B']);
    expect(r.added).toBe(2);
    expect(r.agenda[0].end).toBe('2027-04-13T07:10:00Z');   // 90 minutes by default

    // synced, then the database changes: A moves a day, B is declined
    const synced = r.agenda.map((a) => ({ ...a, googleEventId: `g-${a.opportunityId}` }));
    const moved = visits.map((v) => ({ ...v }));
    moved[0].visitStart = at('2027-04-14 08:00');
    moved[1].stage = 'Closed Lost';
    r = mergeAgenda(synced, moved, 'Luxembourg', stages, TZ);
    expect(r.updated).toBe(1);
    expect(r.removed.map((a) => a.googleEventId)).toEqual(['g-B']);
    expect(r.agenda[0].googleEventId).toBe('g-A');
    expect(r.agenda[0].start).toBe(at('2027-04-14 08:00'));

    // nothing changed
    r = mergeAgenda(r.agenda, moved, 'Luxembourg', stages, TZ);
    expect(r.updated + r.added + r.removed.length).toBe(0);
  });

  it('adopts an older unlinked entry for the same organization on the same day', () => {
    const old: AgendaItem = { title: 'European Court of Justice', kind: 'Host visit', start: at('2027-04-13 08:00'), end: at('2027-04-13 09:00'), location: '', details: '', publicItem: true, googleEventId: 'g-old' };
    const other: AgendaItem = { title: 'Team breakfast', kind: 'Team meeting', start: at('2027-04-13 07:00'), end: at('2027-04-13 07:30'), location: '', details: '', publicItem: false };
    const r = mergeAgenda([old, other], [visit('A', 'Court of Justice, Luxembourg, 2027', 'European Court of Justice', '2027-04-13 07:40')], 'Luxembourg', stages, TZ);
    expect(r.agenda.length).toBe(2);   // no duplicate, own entries untouched
    expect(r.agenda.find((a) => a.opportunityId === 'A')?.googleEventId).toBe('g-old');
    expect(r.removed).toEqual([]);
  });

  it('lists speakers in the details', () => {
    const v = visit('A', 'Court, Luxembourg, 2027', 'Example Court', '2027-04-13 07:40');
    v.speakers = ['Jane Doe, Judge', 'John Doe, Registrar'];
    expect(mergeAgenda([], [v], 'Luxembourg', stages, TZ).agenda[0].details).toBe('Speakers: Jane Doe, Judge; John Doe, Registrar');
  });
});

// MARK: Agenda slides (port of AgendaFlyerTests)

const UTC = 'UTC';
const tour = (days: number): SlideTour => ({
  name: '2027.09 Brussels Study Tour', city: 'Brussels', start: '2027-09-29', end: days === 2 ? '2027-09-30' : days === 3 ? '2027-10-01' : '2027-10-02',
  agenda: [
    { title: 'European Parliament', kind: 'Host visit', start: '2027-09-29T10:00:00Z', end: '2027-09-29T12:30:00Z', location: 'Example Street 1', details: 'Speakers: Jane Doe, MEP; John Doe, Adviser\nBring your badge.', publicItem: true },
    { title: 'NATO Headquarters', kind: 'Host visit', start: '2027-09-30T10:00:00Z', end: '2027-09-30T12:00:00Z', location: '', details: '', publicItem: true },
    { title: 'Team briefing', kind: 'Team meeting', start: '2027-09-29T08:00:00Z', end: '2027-09-29T08:30:00Z', location: '', details: '', publicItem: false },
  ],
});
const run = (content: string, style: Record<string, any>) => ({ textRun: { content, style } });
const presentation = {
  slides: [{ objectId: 'p1', pageElements: [
    { objectId: 'header', shape: { text: { textElements: [run('{{CITY}}, {{shortdates}}\n', { bold: true })] } } },
    { objectId: 'dayBox', transform: { scaleX: 1, scaleY: 1, translateX: 100, translateY: 2000, unit: 'EMU' }, shape: { text: { textElements: [
      { paragraphMarker: { style: { spaceAbove: { magnitude: 6, unit: 'PT' } } } },
      run('{{agenda.day}}\n', { foregroundColor: { opaqueColor: { rgbColor: { blue: 1 } } }, bold: true })] } } },
    { objectId: 'agenda', transform: { scaleX: 1, scaleY: 1, translateX: 100, translateY: 2300, unit: 'EMU' }, shape: { text: { textElements: [
      { paragraphMarker: { style: { indentStart: { magnitude: 10, unit: 'PT' } } } },
      run('{{agenda.time}}', { foregroundColor: { opaqueColor: { rgbColor: { blue: 0.8 } } } }), run(' ', {}),
      run('{{agenda.title}}\n', { bold: true, link: { url: 'https://example.com' } })] } } },
  ] }],
};

describe('agenda slides (port of AgendaFlyerTests)', () => {
  it('has the tour-wide placeholders', () => {
    const g = slideGlobals(tour(3));
    expect(g['{{CITY}}']).toBe('BRUSSELS');
    expect(g['{{shortdates}}']).toBe('9/29 – 10/1 2027');
    expect(g['{{day1}}']).toBe('WEDNESDAY • 9/29 2027');
    expect(g['{{day3}}']).toBe('FRIDAY • 10/1 2027');
    expect(g['{{day4}}']).toBe('');
    expect(g['{{daycount}}']).toBe('three');
    expect(g['{{dates}}']).toBe('29 September – 1 October 2027');
    expect(slideGlobals(tour(4))['{{daycount}}']).toBe('four');
  });

  it('flows any number of days into the agenda box', () => {
    for (const days of [2, 4]) {
      const { requests, layout } = fillSlideRequests(presentation, tour(days), UTC);
      expect(layout).toBe('agenda box');
      const insert = requests.find((r) => r.insertText)!.insertText;
      const lines = (insert.text as string).split('\n');
      expect(lines.filter((l) => l.includes(' • ')).length).toBe(days);
      expect(lines.slice(0, 4)).toEqual(['WEDNESDAY • 9/29 2027', '10:00 – 12:30 European Parliament', 'THURSDAY • 9/30 2027', '10:00 – 12:00 NATO Headquarters']);   // the internal entry is left out
      expect(requests.some((r) => r.deleteObject?.objectId === 'dayBox')).toBe(true);
      const move = requests.find((r) => r.updatePageElementTransform)!.updatePageElementTransform;
      expect(move.transform.translateY).toBe(2000);
      expect(move.transform.translateX).toBe(100);
    }
  });

  it('keeps each part in its own formatting', () => {
    const { requests } = fillSlideRequests(presentation, tour(2), UTC);
    const styles = requests.filter((r) => r.updateTextStyle).map((r) => r.updateTextStyle);
    const range = (s: any) => [s.textRange.startIndex, s.textRange.endIndex];
    expect(range(styles[0])).toEqual([0, 21]);   // "WEDNESDAY • 9/29 2027"
    expect(styles[0].fields).toBe('bold,foregroundColor');
    expect(range(styles[1])).toEqual([22, 35]);
    expect(range(styles[2])).toEqual([36, 55]);
    expect(styles[2].fields).toBe('bold');   // the link is not copied
    const paragraphs = requests.filter((r) => r.updateParagraphStyle).map((r) => r.updateParagraphStyle);
    expect(paragraphs[0].fields).toBe('spaceAbove');
    expect(paragraphs[1].fields).toBe('indentStart');
    const replaced = requests.filter((r) => r.replaceAllText).map((r) => r.replaceAllText.containsText.text);
    expect(replaced).toContain('{{CITY}}');
  });

  it('finds the agenda box and detects an entry slide', () => {
    expect(agendaBoxIn(presentation)?.objectId).toBe('agenda');
    const p = { slides: [{ objectId: 's1', pageElements: [{ objectId: 'x', shape: { text: { textElements: [run('{{title}}', {})] } } }] }] };
    const r = fillSlideRequests(p, tour(2), UTC);
    expect(r.layout).toBe('entry slide');
    // one duplicate per public entry, the original removed, the placeholders replaced on the copies
    expect(r.requests.filter((x) => x.duplicateObject).length).toBe(2);
    expect(r.requests.some((x) => x.deleteObject?.objectId === 's1')).toBe(true);
    expect(fillSlideRequests({ slides: [] }, tour(2), UTC).layout).toBe('');
  });

  it('formats entries with speakers split out', () => {
    const e = slideEntries(tour(2).agenda, UTC);
    expect(e.map((x) => x.title)).toEqual(['European Parliament', 'NATO Headquarters']);
    expect(e[0]).toMatchObject({ date: 'Wednesday, 29 September 2027', time: '10:00 – 12:30', speakers: 'Jane Doe, MEP\nJohn Doe, Adviser', details: 'Bring your badge.' });
  });
});
