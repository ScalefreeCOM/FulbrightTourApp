import { fold } from './invitationLetter';
import type { Addressee } from './invitationLetter';
import { extractJson } from '../services/ai';

/**
 * Web research for an invitation letter: goals and strategies of the addressee and their office, what the host does on
 * the program's topic, and quotes that fit it.
 * A quote is only used if its exact words (and the speaker) are found on the page it comes from, because AI answers
 * sometimes invent quotes or change their wording. Port of Logic/LetterResearch.swift.
 */

export interface Source { title: string; url: string }
export interface Quote { text: string; speaker: string; occasion: string; url: string }
export interface Research {
  facts: { text: string; url: string }[];
  /** Candidates from `parseResearch`; after `verifyQuotes` only those found word for word on a page. */
  quotes: Quote[];
  sources: Source[];
  /** Quotes left out because no page confirmed them. */
  unconfirmed: number;
}

export function researchQuestion(a: Addressee, organization: string, topic: string, topicDetails: string, sample: string): string {
  return 'We prepare an official letter asking this host to receive a group of Fulbright grantees and alumni.\n'
    + `Host: ${organization || a.accountName}\nAddressee: ${a.name}${a.title ? `, ${a.title}` : ''}\nTopic of the program: ${topic}\n`
    + (topicDetails.trim() ? `Background on the topic: ${topicDetails.trim().slice(0, 1500)}\n` : '')
    + '\nThe topic is the bridge between the addressee or their office and our delegation. Look for anything public and '
    + 'professional that links them to the topic, so the letter can show why this conversation matters to both sides.\n'
    + 'Always search the web. Find:\n'
    + '1. Up to 8 such links, strongest first, each with the address of its page:\n'
    + '- goals, priorities and strategies the addressee has stated publicly in this office (professional only, nothing about '
    + 'their private life, and only if the page is clearly about this person);\n'
    + '- the strategy, current goals and programs of the office or institution (strategy papers, work programs, annual '
    + 'reports), and its mandate;\n'
    + '- anything else that ties them to the topic: speeches, publications, initiatives, events, earlier posts or expertise '
    + 'of the addressee, and ties to the United States, to transatlantic exchange or to Fulbright.\n'
    + 'Word each one so that the link to the topic is clear, but do not stretch it: leave out what is only loosely related.\n'
    + 'Say who holds the goal (the person or the institution) and since when. Prefer the host\'s own website and the last two '
    + 'years; leave out plans that have ended or were replaced.\n'
    + '2. Up to 4 short quotes (at most 40 words) that fit the topic, by the addressee, the host\'s leadership or an official '
    + 'document of the host. Copy them word for word from the page, as published, without omissions and without translating; '
    + `only quotes in the language of this text: "${sample.slice(0, 200)}". Give the address of the page with the exact words. `
    + 'The speaker is who says these words: the author of the speech or text, not a person it only cites or mentions. '
    + 'Leave out anything partisan, controversial or critical of a government. If you find no fitting quote, return none; '
    + 'never compose or paraphrase one.\n'
    + 'Reply with JSON only: {"facts": [{"text": "...", "url": "..."}], "quotes": [{"text": "exact words", "speaker": "name of '
    + 'the person or institution", "occasion": "e.g. speech at ..., date", "url": "..."}]}';
}

/** Words and numbers, folded ("5 %" and "50 %" must differ). */
const quoteWords = (s: string): string[] => fold(s).split(/[^\p{L}\p{N}]+/u).filter(Boolean);

export function containsText(text: string, part: string): boolean {
  const p = quoteWords(part);
  return p.length > 0 && ` ${quoteWords(text).join(' ')} `.includes(` ${p.join(' ')} `);
}

/** The readable text of a web page. */
export function pageText(html: string): string {
  return html
    .replace(/<(script|style|noscript)\b[\s\S]*?<\/\1>|<!--[\s\S]*?-->|<[^>]+>/gi, ' ')
    .replace(/&([A-Za-z])(uml|acute|grave|circ|cedil|tilde|ring);/g, '$1')
    .replace(/&szlig;/g, 'ß')
    .replace(/&#(\d+);/g, (_, n: string) => String.fromCodePoint(Math.min(Number(n), 0x10ffff)))
    .replace(/&#?\w+;/g, ' ');
}

/** An https address on the public internet (the addresses come from an AI answer). */
export function isPublicPage(url: string): boolean {
  const m = /^https:\/\/([a-z0-9.-]+)(?:[/?#]|$)/i.exec(url);
  if (!m) return false;
  const h = m[1].toLowerCase();
  return h.includes('.') && !/^[0-9.]+$/.test(h) && !/\.(local|internal|localhost)$/.test(h);
}

const text = (v: unknown): string => (typeof v === 'string' ? v.trim() : '');
const list = (v: unknown): Record<string, unknown>[] => (Array.isArray(v) ? v.filter((x) => x && typeof x === 'object') : []);

export function parseResearch(r: { answer: string; sources: Source[] }): Research | null {
  const o = extractJson<Record<string, unknown>>(r.answer);
  if (!o || typeof o !== 'object' || r.sources.length === 0) return null;
  return {
    facts: list(o.facts).map((f) => ({ text: text(f.text), url: isPublicPage(text(f.url)) ? text(f.url) : '' })).filter((f) => f.text).slice(0, 8),
    quotes: list(o.quotes).map((q) => ({ text: text(q.text), speaker: text(q.speaker), occasion: text(q.occasion), url: text(q.url) }))
      .filter((q) => quoteWords(q.text).length >= 5 && quoteWords(q.speaker).length > 0).slice(0, 4),
    sources: r.sources.filter((s) => isPublicPage(s.url)),
    unconfirmed: 0,
  };
}

/** Keeps the quotes whose exact words and speaker are on the page given for them or on one of the sources. `load` returns null if unreadable. */
export function verifyQuotes(r: Research, load: (url: string) => string | null): Research {
  const pages = new Map<string, string | null>();
  const quotes: Quote[] = [];
  for (const q of r.quotes) {
    const url = [q.url, ...r.sources.slice(0, 5).map((s) => s.url)].filter(isPublicPage).find((u) => {
      if (!pages.has(u)) { const html = load(u); pages.set(u, html === null ? null : pageText(html)); }
      const page = pages.get(u);
      return !!page && containsText(page, q.text) && containsText(page, quoteWords(q.speaker).at(-1)!);
    });
    if (url) quotes.push({ ...q, url });
  }
  return { ...r, quotes, unconfirmed: r.quotes.length - quotes.length };
}

const cite = (q: Quote): string => `“${q.text}” — ${q.speaker}${q.occasion ? `, ${q.occasion}` : ''}`;

/** The research as part of the letter prompt ('' = nothing found). */
export function researchText(r: Research | null | undefined): string {
  if (!r || (r.facts.length === 0 && r.quotes.length === 0)) return '';
  return `\n\nWEB RESEARCH ON THE HOST AND THE TOPIC:\n${r.facts.map((f) => `- ${f.text}`).join('\n')}`
    + (r.quotes.length ? `\nQUOTES:\n${r.quotes.map((q) => `- ${cite(q)}`).join('\n')}` : '');
}

/** The confirmed quotes that the letter really uses. */
export const usedQuotes = (body: string, r: Research): Quote[] => r.quotes.filter((q) => containsText(body, q.text));

/** Quoted passages in the letter that are neither a confirmed quote nor in the given texts (sample, topic). */
export function unconfirmedQuotes(body: string, r: Research | null, allowed: string[]): string[] {
  const ok = [...allowed, ...(r?.quotes.map((q) => q.text) ?? [])];
  return [...body.matchAll(/[“„«"]([^“”„«»"]+)[”“»"]/g)].map((m) => m[1])
    .filter((q) => quoteWords(q).length >= 5 && !ok.some((t) => containsText(t, q)));
}

/** Comment on the Doc, so the reviewers can check the quote. */
export const quoteComment = (q: Quote): string =>
  `Quote used in this letter: ${cite(q)}. Source: ${q.url}\nPlease check that it fits, then resolve this comment.`;
