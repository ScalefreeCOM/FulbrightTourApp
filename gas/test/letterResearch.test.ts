import { describe, expect, it } from 'vitest';
import { isPublicPage, pageText, parseResearch, unconfirmedQuotes, verifyQuotes } from '../src/core/letterResearch';

const sources = [{ title: 'a', url: 'https://example.com/a' }];
const q = (text: string, speaker = 'Jane Doe') => ({ text, speaker, occasion: '', url: '' });
const research = (quotes: ReturnType<typeof q>[]) => ({ facts: [], quotes, sources, unconfirmed: 0 });

describe('letter research', () => {
  it('needs sources', () => {
    expect(parseResearch({ answer: '{"facts": [{"text": "x"}]}', sources: [] })).toBeNull();
    expect(parseResearch({ answer: 'nothing', sources })).toBeNull();
    expect(parseResearch({ answer: '{"facts": [{"text": "x"}]}', sources })?.facts).toEqual([{ text: 'x', url: '' }]);
    expect(parseResearch({ answer: '{"facts": [{"text": "x", "url": "https://example.com/a"}]}', sources })?.facts[0].url).toBe('https://example.com/a');
  });

  it('confirms only exact words, numbers and the speaker', () => {
    const load = () => '<script>We will spend 50 percent on everything</script><p>Jane Doe: We will spend 5 percent on <i>gr&uuml;ne</i> energy.</p>';
    const ok = (text: string, speaker?: string) => verifyQuotes(research([q(text, speaker)]), load).quotes.length === 1;
    expect(ok('we will spend 5 percent on grüne energy')).toBe(true);
    expect(ok('We will spend 50 percent on grüne energy')).toBe(false);
    expect(ok('We will spend 50 percent on everything')).toBe(false);
    expect(ok('We will spend 5 percent on grüne energy', 'John Example')).toBe(false);
    expect(verifyQuotes(research([q('We will spend 5 percent on')]), () => null).unconfirmed).toBe(1);
  });

  it('opens only public https pages', () => {
    expect(isPublicPage('https://www.example.com/x')).toBe(true);
    for (const u of ['http://example.com', 'https://localhost/x', 'https://127.0.0.1/x', 'https://a.internal/x', 'https://user@example.com', 'https://example.com:8080/', 'file:///etc/hosts']) expect(isPublicPage(u), u).toBe(false);
    expect(pageText('<p>a&nbsp;b</p>').trim()).toBe('a b');
  });

  it('finds quotes without a source but allows the topic and sample', () => {
    expect(unconfirmedQuotes('The topic “Financing the Future of our Europe” and “short one”.', null, ['Financing the Future of our Europe'])).toEqual([]);
    expect(unconfirmedQuotes('You said “we all need more of everything”.', null, [])).toHaveLength(1);
  });
});
