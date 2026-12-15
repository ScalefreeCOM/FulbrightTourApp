import { describe, expect, it } from 'vitest';
import type { Draft, Quote, Summary } from '../src/core/feedback';
import { APP_FOOTER, blocks, endIndexOf, fillRequests, internalReportHTML, placeholderValues, reportHTML, resolve } from '../src/core/reportDocument';

/** A Docs API document: "Header\n" (1–8), "{{title}}\n" (8–18), "{{body}}\n" (18–27). */
const template = { body: { content: [
  { endIndex: 1, sectionBreak: {} },
  { startIndex: 1, endIndex: 8, paragraph: { elements: [{ startIndex: 1, textRun: { content: 'Header\n' } }] } },
  { startIndex: 8, endIndex: 18, paragraph: { elements: [{ startIndex: 8, textRun: { content: '{{title}}\n' } }] } },
  { startIndex: 18, endIndex: 27, paragraph: { elements: [{ startIndex: 18, textRun: { content: '{{body}}\n' } }] } },
] } };

const quotes: Quote[] = [
  { id: 'Q1', text: 'Brussels was eye-opening.', attribution: 'Jane Doe', question: 'Quote?' },
  { id: 'A1', text: 'Too rushed on Thursday.', question: 'Pacing?' },
];
const draft: Draft = { title: 'A week in Brussels', lead: 'Lead {{Q1}}', sections: [{ heading: 'Visits', paragraphs: ['As one put it, {{A1}} Then {{Q9}} more.'] }], highlightQuotes: ['Q1'] };
const sources: Record<string, string> = { V1: 'Confirmed host visit in Salesforce: Example Agency', G1: 'Tour agenda: Example Dinner', A1: 'Feedback form: anonymous answer to “Pacing?”' };

describe('report document', () => {
  it('resolves markers with exact italic ranges', () => {
    const r = resolve('As one put it, {{A1}} Then {{Q9}} more.', quotes);
    expect(r.text).toBe('As one put it, “Too rushed on Thursday.” — a participant Then more.');
    expect(r.italic.length).toBe(1);
    expect(r.text.slice(r.italic[0][0], r.italic[0][1])).toBe('“Too rushed on Thursday.”');
  });

  it('skips what the template has placeholders for', () => {
    const b = blocks(draft, quotes, 'Voices', 'INTERNAL', '{{title}}\n{{body}}');
    // Q1 is already quoted in the lead: not highlighted again
    expect(b.map((x) => x.style)).toEqual(['classification', 'lead', 'heading', 'paragraph']);
    const withHighlight = blocks({ ...draft, lead: 'Lead' }, quotes, 'Voices', 'INTERNAL', '{{title}}\n{{body}}');
    expect(withHighlight.map((x) => x.style)).toEqual(['classification', 'lead', 'heading', 'paragraph', 'heading', 'quote']);
    expect(withHighlight.at(-1)?.text).toBe('“Brussels was eye-opening.” — Jane Doe');
    // no banner for an empty classification (the publication report)
    expect(blocks(draft, quotes, 'V', '', '')[0].style).toBe('title');
    expect(blocks(draft, quotes, 'V', 'X', '{{classification}} {{title}} {{lead}} {{body}}')[0].style).toBe('heading');
  });

  it('fills the body placeholder, then replaces the rest', () => {
    const facts = { tourName: '2026.09 Brussels Study Tour', city: 'Brussels', start: '2026-09-30', end: '2026-10-03', visits: [], agenda: [], timeZone: 'Europe/Brussels' };
    const list = blocks(draft, quotes, 'Voices', 'FOR PUBLICATION', 'Header\n{{title}}\n{{body}}\n');
    const values = placeholderValues(draft, quotes, 'FOR PUBLICATION', facts, '2026-10-10T10:00:00Z');
    expect(values.dates).toBe('30th September – 3rd October 2026');
    expect(values.year).toBe('2026');
    expect(values.date).toBe('10th October 2026');
    expect(Object.values(values).some((v) => v.includes('2026.09'))).toBe(false);   // never the program name
    const r = fillRequests(template, list, values, { red: 0, green: 0.5, blue: 0 });
    // the placeholder is deleted and the article inserted at its index, before any text replacement
    expect(r[0].deleteContentRange.range).toEqual({ startIndex: 18, endIndex: 26 });
    expect(r[1].insertText.location.index).toBe(18);
    const text = r[1].insertText.text as string;
    expect(text.startsWith('FOR PUBLICATION\nLead “Brussels was eye-opening.” — Jane Doe\nVisits\n')).toBe(true);
    const first = r.findIndex((x) => x.replaceAllText);
    expect(r.slice(0, first).every((x) => !x.replaceAllText)).toBe(true);
    expect(r.slice(first).every((x) => x.replaceAllText)).toBe(true);
    expect(r.filter((x) => x.updateParagraphStyle?.paragraphStyle.namedStyleType === 'HEADING_2').length).toBe(1);
    const end = 18 + text.length;
    for (const s of r.map((x) => x.updateTextStyle ?? x.updateParagraphStyle).filter(Boolean)) {
      expect(s.range.startIndex).toBeGreaterThanOrEqual(18);
      expect(s.range.endIndex).toBeLessThanOrEqual(end);
    }
  });

  it('appends at the end without a body placeholder', () => {
    const doc = { body: { content: [{ startIndex: 1, endIndex: 8, paragraph: { elements: [{ startIndex: 1, textRun: { content: 'Header\n' } }] } }] } };
    const r = fillRequests(doc, [{ style: 'heading', text: 'H', italic: [], footnotes: [], superscript: [] }], {}, { red: 0, green: 0, blue: 0 });
    expect(r.some((x) => x.deleteContentRange)).toBe(false);
    expect(r[0].insertText.location.index).toBe(7);
    expect(r[0].insertText.text).toBe('\nH');
  });

  it('turns citations into footnotes at the end of the sentence', () => {
    const r = resolve('We met the agency. [[V1, G1]] Pace was an issue: {{A1}} Odd claim. [[X9]]', quotes, sources);
    expect(r.text).toBe('We met the agency. Pace was an issue: “Too rushed on Thursday.” — a participant Odd claim.');
    expect(r.footnotes.map((f) => f.text)).toEqual(['Confirmed host visit in Salesforce: Example Agency; Tour agenda: Example Dinner', 'Feedback form: anonymous answer to “Pacing?”']);   // unknown X9 dropped
    expect(r.text.slice(0, r.footnotes[0].offset)).toBe('We met the agency.');
    expect(r.text.slice(r.italic[0][0], r.italic[0][1])).toBe('“Too rushed on Thursday.”');
  });

  it('turns internal references into endnotes', () => {
    const d: Draft = { title: 'T', lead: 'Lead. [[V1]]', sections: [{ heading: 'H', paragraphs: ['One. [[G1]] Two. [[V1]]', 'Pace: {{A1}}'] }] };
    const list = blocks(d, quotes, 'V', 'C', '{{classification}} {{title}} {{body}}', Object.entries(sources).map(([id, text]) => ({ id, text })));
    // numbers in the text (V1 cited twice keeps 1), then the numbered list
    expect(list.map((b) => b.text)).toEqual(['Lead.1', 'H', 'One.2 Two.1', 'Pace: “Too rushed on Thursday.” — a participant3', 'Sources',
      '1. Confirmed host visit in Salesforce: Example Agency', '2. Tour agenda: Example Dinner', '3. Feedback form: anonymous answer to “Pacing?”']);
    expect(list[2].superscript).toEqual([[4, 5], [10, 11]]);
    expect(list.at(-1)?.style).toBe('endnote');
    expect(list[3].text.slice(list[3].italic[0][0], list[3].italic[0][1])).toBe('“Too rushed on Thursday.”');
    const r = fillRequests(template, list, {}, { red: 0, green: 0, blue: 0 });
    const supers = r.filter((x) => x.updateTextStyle?.fields === 'baselineOffset');
    expect(supers.length).toBe(4);
    expect(supers[0].updateTextStyle.range).toEqual({ startIndex: 23, endIndex: 24 });   // body starts at 18: "Lead.1"
    const paras = r.filter((x) => x.updateParagraphStyle).map((x) => x.updateParagraphStyle.paragraphStyle);
    expect(paras.filter((p) => p.alignment === 'START').length).toBe(3);
  });

  it('has no references in the publication report', () => {
    const d: Draft = { title: 'T', lead: 'Lead. [[V1]]', sections: [{ heading: 'H', paragraphs: ['One. [[G1]]'] }], highlightQuotes: ['Q1'] };
    const list = blocks(d, [quotes[0]], 'V', 'C', '{{classification}} {{title}} {{body}}', []);
    expect(list.map((b) => b.text)).toEqual(['Lead.', 'H', 'One.', 'V', '“Brussels was eye-opening.” — Jane Doe']);
    expect(list.every((b) => b.superscript.length === 0)).toBe(true);
  });

  it('puts the executive summary as bullets and the app line last', () => {
    const d: Draft = { ...draft, executiveSummary: ['Satisfaction 4.6 of 5. [[V1]]', 'Next time: fewer visits per day.'] };
    const list = blocks(d, quotes, 'Voices', 'INTERNAL', '{{title}}\n{{body}}', [{ id: 'V1', text: 'Feedback form' }]);
    expect(list.map((b) => b.style).slice(0, 5)).toEqual(['classification', 'lead', 'heading', 'bullet', 'bullet']);
    expect(list[2].text).toBe('Executive summary');
    expect(list[3].text).toBe('Satisfaction 4.6 of 5.1');   // the endnote number
    const r = fillRequests(template, list, {}, { red: 0, green: 0, blue: 0 }, APP_FOOTER);
    expect(r.filter((x) => x.createParagraphBullets).length).toBe(2);
    // the footer is inserted first, at the very end of the template
    expect(r[0].insertText.location.index).toBe(endIndexOf(template));
    expect(r[0].insertText.text).toBe('\n' + APP_FOOTER);
    const summary: Summary = { responseCount: 1, roles: { quoteSources: [] }, ratings: [], choices: [], quotes: [], consented: 0, named: 0, answers: [] };
    const html = internalReportHTML(d, summary, { tourName: 'x', city: 'Example City', start: '2026-09-30', end: '2026-10-02', visits: [], agenda: [], timeZone: 'UTC' });
    expect(html).toContain('<h2>Executive summary</h2><ul><li>Satisfaction 4.6 of 5.');
    expect(html.endsWith(`<p style="font-size:9pt">${APP_FOOTER}</p></body></html>`)).toBe(true);
  });

  it('lists sources only in the internal copy for checking', () => {
    const summary: Summary = { responseCount: 1, roles: { quoteSources: [] }, ratings: [], choices: [], quotes: [quotes[0]], consented: 1, named: 1, answers: [quotes[1]] };
    const facts = { tourName: 'x', city: 'Brussels', start: '2026-09-30', end: '2026-10-02', visits: [{ organization: 'Example Agency', speakers: [] }], agenda: [], timeZone: 'UTC' };
    const d: Draft = { title: 'T', lead: 'Lead. [[V1]]', sections: [{ heading: 'H', paragraphs: ['Rushed. [[A1]] Again. [[V1]]'] }] };
    expect(reportHTML(d, summary)).not.toContain('<sup>');
    expect(internalReportHTML(d, summary, facts)).not.toContain('<sup>');
    const checked = internalReportHTML(d, summary, facts, true);
    expect(checked).toContain('Lead.<sup>1</sup>');
    expect(checked).toContain('Again.<sup>1</sup>');   // same source, same number
    expect(checked).toContain('<li>Feedback form: anonymous answer to “Pacing?”</li>');
  });
});
