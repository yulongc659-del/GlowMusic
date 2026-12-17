// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { test } from 'vitest';
import fixture from '../fixtures/lyrics.json';
import { readTtml } from '../support/ttml-fixtures';
import { ttml, lyricText } from '../support/lyrics';
import { attachTranslationLrc, parseLRC, parseTTML, parseYRC } from '../../src/core/lyrics/parser';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import { resolveLineLongNoteUnits } from '../../src/core/engine/longNote';
import { backfillTtmlTranslationsFromLrc, parseFallbackLyrics, structuredLyricsToTtml } from '../../server/providers/fallbackParser.mjs';

test('F03 Node backfill preserves line-level TTML body and timing', () => {
  const original = structuredLyricsToTtml({ type: 'Line', data: [{ startTime: 10, endTime: 12, text: 'Blue river' }] });
  assert.deepEqual(parseTTML(original).map(lyricText), ['Blue river']);
  const filled = backfillTtmlTranslationsFromLrc(original, '[00:10.00]蓝河');
  assert.equal(filled.attachedCount, 1);
  assert.equal(backfillTtmlTranslationsFromLrc(filled.xml, '[00:10.00]蓝河').xml, filled.xml);
  const lines = parseTTML(filled.xml).map((line) => [lyricText(line), line.startTime, line.endTime, line.translation]);
  assert.deepEqual(lines, [['Blue river', 10, 12, '蓝河']]);
});

test('F14 untimed span inherits the parent interval', () => {
  const times = parseTTML(fixture.regressions.untimedSpan)[0].syllables.map((s) => [s.startTime, s.endTime]);
  assert.deepEqual(times, [[10, 12]]);
});

test('F14 valid t:p and t:span parse by local name', () => {
  const lines = parseTTML(fixture.regressions.prefixed).map(lyricText);
  assert.deepEqual(lines, ['灯']);
});

test('F14 sibling backing vocals receive independent line and syllable IDs', () => {
  const lines = parseTTML(fixture.regressions.siblingBacking);
  const result = {
    roles: lines.filter((line) => line.role === 'backing').map(lyricText),
    distinctLines: new Set(lines.map((line) => line.id)).size,
    distinctSyllables: new Set(lines.flatMap((line) => line.syllables.map((syllable) => syllable.id))).size,
  };
  assert.deepEqual(result, { roles: ['b', 'c'], distinctLines: 3, distinctSyllables: 3 });
});

test('F15 YRC preserves literal parentheses between timing tags', () => {
  assert.deepEqual(parseYRC('[10000,2000](10000,1000,0)A(B)C(11000,1000,0)D').map(lyricText), ['A(B)CD']);
});

test('F15 enhanced LRC preserves text before the first word timestamp', () => {
  assert.deepEqual(parseLRC('[00:10]Blue <00:11>river').map(lyricText), ['Blue river']);
});

test('F15 direct LRC and Node serialized TTML apply the declared offset once', async () => {
  const content = '[offset:500]\n[00:10.00]Blue river\n[00:12.00]Second line';
  const parsed = await parseFallbackLyrics({ format: 'lrc', content });
  assert.ok(parsed);
  assert.deepEqual([parseLRC(content)[0].startTime, parseTTML(structuredLyricsToTtml(parsed))[0].startTime], [10.5, 10.5]);
});

test('F16 one nearest translation is consumed once', () => {
  const original = parseLRC('[00:10.00]First phrase\n[00:10.30]Second phrase');
  const translations = attachTranslationLrc(original, '[00:10.14]蓝河').map((line) => line.translation);
  assert.deepEqual(translations, ['蓝河', undefined]);
});

for (const count of [8, 9]) {
  test('F17 char mode emphasizes each eligible Han glyph in a ' + count + '-glyph phrase', () => {
    const spans = Array.from(fixture.regressions.charModeText).slice(0, count)
      .map((char, i) => '<span begin="' + (i * 2) + 's" end="' + (i * 2 + 2) + 's">' + char + '</span>').join('');
    const [line] = parseTTML(ttml('<p begin="0s" end="' + (count * 2) + 's">' + spans + '</p>'));
    const units = resolveLineLongNoteUnits(line, { ...DEFAULT_ENGINE_CONFIG, zhTriggerMode: 'char' }).list
      .filter((unit) => unit.isLongNote).map((unit) => unit.text);
    assert.deepEqual(units, Array.from(fixture.regressions.charModeText).slice(0, count));
  });
}

test('F34 restores all 19 translations with prefixed metadata and keeps inline L3', () => {
  const xml = readTtml(fixture.samples[1].file);
  const p = Array.from(new DOMParser().parseFromString(xml, 'application/xml').getElementsByTagName('p'));
  const l3 = p.find((node) => node.getAttribute('itunes:key') === 'L3')!;
  const lines = parseTTML(xml);
  assert.equal(lines.length, 19);
  const total = lines.filter((line) => line.translation?.trim()).length;
  const l3Time = l3.getAttribute('begin')!.split(':').reduce((time, part) => 60 * time + Number(part), 0);
  const l3Translation = lines.find((line) => line.role === 'lead' && line.startTime === l3Time)?.translation;
  const inline = Array.from(l3.children).find((span) => span.getAttribute('ttm:role') === 'x-translation')?.textContent?.trim();
  assert.equal(total, 19);
  assert.ok(inline);
  assert.equal(l3Translation, inline);
});
