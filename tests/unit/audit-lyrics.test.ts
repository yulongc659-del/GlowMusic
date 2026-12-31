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

test('Hangul syllable-by-syllable words merge within spaces and accumulate total word duration', () => {
  const xml = ttml(
    '<p begin="0s" end="4.5s">' +
      '<span begin="0.0s" end="0.3s">사</span>' +
      '<span begin="0.3s" end="0.6s">랑</span>' +
      '<span begin="0.6s" end="0.9s">해</span>' +
      '<span begin="0.9s" end="1.2s">요</span>' +
      '<span begin="1.2s" end="1.5s">아</span> ' +
      '<span begin="1.5s" end="1.8s">너</span>' +
      '<span begin="1.8s" end="2.1s">를</span>' +
      '<span begin="2.1s" end="2.4s"> 기</span>' +
      '<span begin="2.4s" end="2.7s">억</span>' +
      '<span begin="2.7s" end="3.0s">해</span>' +
      '<span begin="3.0s" end="3.3s">줘</span>' +
    '</p>'
  );
  const [line] = parseTTML(xml);
  const resolved = resolveLineLongNoteUnits(line, DEFAULT_ENGINE_CONFIG);
  assert.deepEqual(
    resolved.list.map((u) => [u.text, Number(u.duration.toFixed(2)), u.isLongNote]),
    [
      ['사랑해요아', 1.5, true],
      ['너를', 0.6, false],
      ['기억해줘', 1.2, true],
    ]
  );

  // 8-char Hangul word stays blocked by 7-char limit
  const longXml = ttml(
    '<p begin="0s" end="2.4s">' +
      Array.from('사랑해요사랑해요').map((ch, i) =>
        `<span begin="${(i * 0.3).toFixed(1)}s" end="${((i + 1) * 0.3).toFixed(1)}s">${ch}</span>`
      ).join('') +
    '</p>'
  );
  const [longLine] = parseTTML(longXml);
  const longResolved = resolveLineLongNoteUnits(longLine, DEFAULT_ENGINE_CONFIG);
  assert.equal(longResolved.list.length, 1);
  assert.equal(longResolved.list[0].blockedByPhraseLength, true);
  assert.equal(longResolved.list[0].isLongNote, false);

  // Non-space-delimited Japanese Kana must NOT falsely merge across syllables
  const kanaXml = ttml(
    '<p begin="0s" end="1.5s">' +
      Array.from('ありがとう').map((ch, i) =>
        `<span begin="${(i * 0.3).toFixed(1)}s" end="${((i + 1) * 0.3).toFixed(1)}s">${ch}</span>`
      ).join('') +
    '</p>'
  );
  const [kanaLine] = parseTTML(kanaXml);
  const kanaResolved = resolveLineLongNoteUnits(kanaLine, DEFAULT_ENGINE_CONFIG);
  assert.equal(kanaResolved.list.length, 5);
  assert.equal(kanaResolved.list.some((u) => u.isLongNote), false);

  // Hyphenated words are allowed up to 7 occupied characters (hyphens count as occupied slots,
  // but standalone hyphen spans do not contribute duration or inflate Chinese thresholds)
  const hyphenXml = ttml(
    '<p begin="0s" end="13.5s">' +
      '<span begin="0.0s" end="0.4s">오-</span>' +
      '<span begin="0.4s" end="0.8s">오-</span>' +
      '<span begin="0.8s" end="1.2s">오-</span>' +
      '<span begin="1.2s" end="1.6s">오</span> ' +
      '<span begin="1.6s" end="2.1s">Eh-</span>' +
      '<span begin="2.1s" end="2.6s">eh-</span>' +
      '<span begin="2.6s" end="3.2s">eh</span> ' +
      '<span begin="3.2s" end="4.8s">don\'t</span> ' +
      '<span begin="4.8s" end="5.2s">Oh</span><span begin="5.2s" end="5.8s">-</span><span begin="5.8s" end="6.2s">oh</span> ' +
      '<span begin="6.2s" end="6.8s">Oh</span><span begin="6.8s" end="7.2s">-</span><span begin="7.2s" end="7.8s">oh</span> ' +
      '<span begin="7.8s" end="8.4s">Oh</span><span begin="8.4s" end="9.2s">-</span> ' +
      '<span begin="9.2s" end="10.8s">crystal</span><span begin="10.8s" end="11.0s">-</span> ' +
      '<span begin="11.0s" end="11.4s">오-</span><span begin="11.4s" end="11.8s">오-</span><span begin="11.8s" end="12.2s">오-</span><span begin="12.2s" end="12.6s">오-</span><span begin="12.6s" end="13.0s">오</span> ' +
      '<span begin="13.0s" end="13.5s">---</span>' +
    '</p>'
  );
  const [hyphenLine] = parseTTML(hyphenXml);
  const hyphenResolved = resolveLineLongNoteUnits(hyphenLine, DEFAULT_ENGINE_CONFIG);
  assert.deepEqual(
    hyphenResolved.list.map((u) => [u.text, Number(u.duration.toFixed(2)), u.blockedByPhraseLength, u.isLongNote]),
    [
      ['오-오-오-오', 1.6, false, true],
      ['Eh-eh-eh', 1.6, true, false],
      ["don't", 1.6, false, true],
      ['Oh-oh', 0.8, false, false],
      ['Oh-oh', 1.2, false, true],
      ['Oh-', 0.6, false, false],
      ['crystal-', 1.6, true, false],
      ['오-오-오-오-오', 2.0, true, false],
      ['---', 0, false, false],
    ]
  );

  const zhHyphenXml = ttml(
    '<p begin="0s" end="5.0s">' +
      '<span begin="0.0s" end="0.6s">啊</span><span begin="0.6s" end="1.4s">-</span><span begin="1.4s" end="2.0s">啊</span> ' +
      '<span begin="2.0s" end="2.9s">啊</span><span begin="2.9s" end="3.2s">-</span><span begin="3.2s" end="4.1s">啊</span>' +
    '</p>'
  );
  const [zhHyphenLine] = parseTTML(zhHyphenXml);
  const zhHyphenResolved = resolveLineLongNoteUnits(zhHyphenLine, DEFAULT_ENGINE_CONFIG);
  const expectedTwoZhThreshold = Number(
    (DEFAULT_ENGINE_CONFIG.zhBaseDurationSec + DEFAULT_ENGINE_CONFIG.zhStepDurationSec).toFixed(2)
  );
  assert.deepEqual(
    zhHyphenResolved.list.map((u) => [u.text, u.lyricCharCount, Number(u.requiredThreshold.toFixed(2)), Number(u.duration.toFixed(2)), u.isLongNote]),
    [
      ['啊-啊', 2, expectedTwoZhThreshold, 1.2, false],
      ['啊-啊', 2, expectedTwoZhThreshold, 1.8, true],
    ]
  );
});
