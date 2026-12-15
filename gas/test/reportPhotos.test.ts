import { describe, expect, it } from 'vitest';
import { PHOTOS_HEADING, candidates, choices, dateFromName, insertRequests, photoPrompt, photoToken, removeMarkerRequests } from '../src/core/reportPhotos';
import type { Facts } from '../src/core/feedback';

const img = (name: string, id = name) => ({ id, name, mimeType: 'image/jpeg' });
const name = (day: number, hour: number, i = 0) => `2026-09-${String(day).padStart(2, '0')} ${String(hour).padStart(2, '0')}.${String(i).padStart(2, '0')}.00 Jane Doe [AB${i}].jpg`;

describe('photo candidates (port of ReportPhotosTests)', () => {
  it('reads the date from the file name', () => {
    expect(dateFromName('2026-09-30 10.15.03 Jane Doe [ABC].jpg')).toBe('2026-09-30T10:15:03');
    expect(dateFromName('IMG_0001.jpg')).toBeUndefined();
    expect(dateFromName('2026-13-30 10.15.03 x.jpg')).toBeUndefined();
  });

  it('keeps the days around the tour and sorts by time', () => {
    const files = [img(name(30, 15)), img(name(29, 9)), img(name(20, 9)), img(name(5, 12)), img('notes.txt'), { id: 'x', name: name(30, 8), mimeType: 'application/pdf' }];
    const c = candidates(files, '2026-09-29', '2026-10-01');
    expect(c.map((x) => x.name)).toEqual([name(29, 9), name(30, 15)]);   // 20 and 5 September are too early; pdf and unnamed files are no images
  });

  it('falls back to all photos when none was taken in the tour days', () => {
    expect(candidates([img(name(1, 9)), img(name(2, 9))], '2026-09-29', '2026-10-01').length).toBe(2);
  });

  it('spreads evenly when there are more than the maximum', () => {
    const files = Array.from({ length: 30 }, (_, i) => img(name(29 + Math.floor(i / 15), 6 + (i % 15), i)));
    const c = candidates(files, '2026-09-29', '2026-09-30', 6);
    expect(c.length).toBe(6);
    expect(c[0].fileId).toBe(files[0].id);
    expect(c.map((x) => x.date)).toEqual([...c.map((x) => x.date)].sort());
    expect(candidates(files, '2026-09-29', '2026-09-30', 0)).toEqual([]);
  });
});

describe('photo choice', () => {
  const cands = [1, 2, 3].map((i) => ({ fileId: `f${i}`, name: `p${i}.jpg` }));
  it('accepts known ids once, at most five, with clean captions', () => {
    const r = choices('{"photos":[{"id":"P2","caption":" The group\\noutside "},{"id":"p2","caption":"dup"},{"id":"P9","caption":"x"},{"id":"P1"}]}', cands);
    expect(r.map((x) => [x.photo.fileId, x.caption])).toEqual([['f2', 'The group outside'], ['f1', '']]);
    expect(choices('nonsense', cands)).toEqual([]);
    expect(choices('{"photos": "x"}', cands)).toEqual([]);
  });
});

describe('photo prompt', () => {
  it('contains times and speakers but no file names', () => {
    const facts: Facts = { tourName: 'x', city: 'Brussels', start: '2026-09-29', end: '2026-10-01', attendees: undefined, timeZone: 'Europe/Brussels',
      visits: [{ organization: 'Example Parliament', date: '2026-09-30T08:00:00Z', speakers: ['Jane Doe, MEP'] }], agenda: [{ title: 'Dinner', date: '2026-09-30T17:00:00Z', location: 'Example Street 1' }] };
    const c = [{ fileId: 'f1', name: '2026-09-30 10.15.03 John Roe [ABC].jpg', date: '2026-09-30T10:15:03' }];
    const p = photoPrompt(c, facts, true);
    expect(p.labels).toEqual(['P1 — taken Wed 30 Sep 2026, 10:15']);
    expect(p.prompt).toContain('Example Parliament — speakers: Jane Doe, MEP');
    expect(p.prompt).toContain('Dinner, Example Street 1');
    expect(p.prompt).not.toContain('John Roe');
    expect(p.system).toContain('published');
    expect(photoPrompt(c, facts, false).system).not.toContain('published');
  });
});

describe('document requests', () => {
  const doc = (...paragraphs: string[]) => {
    let at = 1;
    return { body: { content: paragraphs.map((t) => { const p = { startIndex: at, endIndex: at + t.length + 1, paragraph: { elements: [{ startIndex: at, textRun: { content: t + '\n' } }] } }; at += t.length + 1; return p; }) } };
  };

  it('puts the photo section at the marker', () => {
    const r = insertRequests(doc('Title', '{{photos}}', 'Closing'), ['One', 'Two']);
    expect(r[0].deleteContentRange.range).toEqual({ startIndex: 7, endIndex: 17 });
    expect(r[1].insertText.location.index).toBe(7);
    expect(r[1].insertText.text).toBe(`${PHOTOS_HEADING}\n${photoToken(0)}\nOne\n${photoToken(1)}\nTwo\n`.slice(0, -1));
    expect(insertRequests(doc('x'), [])).toEqual([]);
  });

  it('falls back to before Sources, then the end', () => {
    const before = insertRequests(doc('Body', 'Sources', '1. a'), ['One']);
    expect(before[0].insertText.location.index).toBe(6);
    expect(before[0].insertText.text.endsWith('\n')).toBe(true);
    const end = insertRequests(doc('Body'), ['One']);
    expect(end[0].insertText.text.startsWith('\n' + PHOTOS_HEADING)).toBe(true);
  });

  it('removes the marker paragraph when there are no photos', () => {
    expect(removeMarkerRequests(doc('Title', '{{photos}}', 'Closing'))[0].deleteContentRange.range).toEqual({ startIndex: 7, endIndex: 18 });
    expect(removeMarkerRequests(doc('Title'))).toEqual([]);
  });
});
