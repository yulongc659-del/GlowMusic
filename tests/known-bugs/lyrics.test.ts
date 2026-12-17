// @vitest-environment jsdom
import assert from 'node:assert/strict';
import duet from '../fixtures/ttml/02-duet-overlap-and-bg-hell.ttml?raw';
import { knownBug } from '../support/knownBug.mjs';
import { ttml, lyricText } from '../support/lyrics';
import { attachTranslationLrc, parseLRC, parseTTML, parseYRC } from '../../src/core/lyrics/parser';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import { resolveLineLongNoteUnits } from '../../src/core/engine/longNote';
import { backfillTtmlTranslationsFromLrc, parseFallbackLyrics, structuredLyricsToTtml } from '../../server/providers/fallbackParser.mjs';

knownBug('F03 Node backfill preserves line-level TTML body and timing', () => {
  const original = structuredLyricsToTtml({ type: 'Line', data: [{ startTime: 10, endTime: 12, text: 'Blue river' }] });
  assert.deepEqual(parseTTML(original).map(lyricText), ['Blue river']);
  const filled = backfillTtmlTranslationsFromLrc(original, '[00:10.00]蓝河');
  assert.equal(filled.attachedCount, 1);
  assert.equal(backfillTtmlTranslationsFromLrc(filled.xml, '[00:10.00]蓝河').xml, filled.xml);
  return parseTTML(filled.xml).map((line) => [lyricText(line), line.startTime, line.endTime, line.translation]);
}, (lines) => assert.deepEqual(lines, [['Blue river', 10, 12, '蓝河']]));

knownBug('F14 untimed span inherits the parent interval', () =>
  parseTTML(ttml('<p begin="10s" end="12s"><span>灯</span></p>'))[0].syllables.map((s) => [s.startTime, s.endTime]),
  (times) => assert.deepEqual(times, [[10, 12]]));

knownBug('F14 valid t:p and t:span parse by local name', () =>
  parseTTML('<t:tt xmlns:t="http://www.w3.org/ns/ttml"><t:body><t:div><t:p begin="1s" end="2s"><t:span begin="1s" end="2s">灯</t:span></t:p></t:div></t:body></t:tt>').map(lyricText),
  (lines) => assert.deepEqual(lines, ['灯']));

knownBug('F14 sibling backing vocals receive independent line and syllable IDs', () => {
  const lines = parseTTML(ttml('<p begin="10s" end="12s"><span begin="10s" end="12s">a</span>' +
    '<span ttm:role="x-bg"><span begin="10s" end="11s">b</span></span>' +
    '<span ttm:role="x-bg"><span begin="11s" end="12s">c</span></span></p>'));
  return { roles: lines.filter((line) => line.role === 'backing').map(lyricText),
    distinctLines: new Set(lines.map((line) => line.id)).size,
    distinctSyllables: new Set(lines.flatMap((line) => line.syllables.map((syllable) => syllable.id))).size };
}, (result) => assert.deepEqual(result, { roles: ['b', 'c'], distinctLines: 3, distinctSyllables: 3 }));

knownBug('F15 YRC preserves literal parentheses between timing tags', () =>
  parseYRC('[10000,2000](10000,1000,0)A(B)C(11000,1000,0)D').map(lyricText),
  (lines) => assert.deepEqual(lines, ['A(B)CD']));

knownBug('F15 enhanced LRC preserves text before the first word timestamp', () =>
  parseLRC('[00:10]Blue <00:11>river').map(lyricText),
  (lines) => assert.deepEqual(lines, ['Blue river']));

knownBug('F15 direct LRC and Node serialized TTML apply the declared offset once', async () => {
  const content = '[offset:500]\n[00:10.00]Blue river\n[00:12.00]Second line';
  const parsed = await parseFallbackLyrics({ format: 'lrc', content });
  assert.ok(parsed);
  return [parseLRC(content)[0].startTime, parseTTML(structuredLyricsToTtml(parsed))[0].startTime];
}, (times) => assert.deepEqual(times, [10.5, 10.5]));

knownBug('F16 one nearest translation is consumed once', () => {
  const original = parseLRC('[00:10.00]First phrase\n[00:10.30]Second phrase');
  return attachTranslationLrc(original, '[00:10.14]蓝河').map((line) => line.translation);
}, (translations) => assert.deepEqual(translations, ['蓝河', undefined]));

for (const count of [8, 9]) {
  knownBug('F17 char mode emphasizes each eligible Han glyph in a ' + count + '-glyph phrase', () => {
    const spans = Array.from('微光靠近照亮星海夜').slice(0, count)
      .map((char, i) => '<span begin="' + (i * 2) + 's" end="' + (i * 2 + 2) + 's">' + char + '</span>').join('');
    const [line] = parseTTML(ttml('<p begin="0s" end="' + (count * 2) + 's">' + spans + '</p>'));
    return resolveLineLongNoteUnits(line, { ...DEFAULT_ENGINE_CONFIG, zhTriggerMode: 'char' }).list
      .filter((unit) => unit.isLongNote).map((unit) => unit.text);
  }, (units) => assert.deepEqual(units, Array.from('微光靠近照亮星海夜').slice(0, count)));
}


knownBug('F34 restores all 19 translations with prefixed metadata and keeps inline L3', () => {
  const xml = duet;
  const p = Array.from(new DOMParser().parseFromString(xml, 'application/xml').getElementsByTagName('p'));
  const l3 = p.find((node) => node.getAttribute('itunes:key') === 'L3')!;
  const lines = parseTTML(xml);
  assert.equal(lines.length, 19);
  return { total: lines.filter((line) => line.translation?.trim()).length,
    l3: lines.find((line) => line.role === 'lead' && line.startTime === l3.getAttribute('begin')!.split(':').reduce((time, part) => 60 * time + Number(part), 0))?.translation,
    inline: Array.from(l3.children).find((span) => span.getAttribute('ttm:role') === 'x-translation')?.textContent?.trim() };
}, ({ total, l3, inline }) => {
  assert.equal(total, 19);
  assert.ok(inline);
  assert.equal(l3, inline);
});
