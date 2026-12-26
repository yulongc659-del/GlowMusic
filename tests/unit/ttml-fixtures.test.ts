// @vitest-environment jsdom
import { expect, test } from 'vitest';
import { DEFAULT_ENGINE_CONFIG as config } from '../../src/core/config';
import { resolveLineLongNoteUnits } from '../../src/core/engine/longNote';
import { parseTTML } from '../../src/core/lyrics/parser';
import { LyricEngineGL } from '../../src/renderer/LyricEngineGL';
import fixtures from '../fixtures/lyrics.json';
import { readTtml } from '../support/ttml-fixtures';

test.each(fixtures.samples)('parses $file with stable timing and density', ({ file, lines, syllables, uniqueTokens }) => {
  const parsed = parseTTML(readTtml(file));
  const tokens = parsed.flatMap((line) => line.syllables);
  expect(parsed).toHaveLength(lines);
  expect(tokens).toHaveLength(syllables);
  expect(parsed.map((line) => line.startTime)).toEqual(parsed.map((line) => line.startTime).sort((a, b) => a - b));
  for (const syllable of tokens) {
    expect(Number.isFinite(syllable.startTime)).toBe(true);
    expect(syllable.endTime).toBeGreaterThan(syllable.startTime);
  }
  if (uniqueTokens !== null) {
    expect(new Set(tokens.map(({ text }) => text)).size).toBe(uniqueTokens);
  }
});

test('threshold sample uses v3.1 baseline and expected long-note units', () => {
  const v31Config = {
    ...config,
    zhBaseDurationSec: fixtures.thresholds.hanBaseSec,
    zhStepDurationSec: fixtures.thresholds.hanStepSec,
    enWordDurationSec: fixtures.thresholds.englishSec,
  };
  const lines = parseTTML(readTtml(fixtures.samples[0].file));
  const resolve = (opts = v31Config) => lines.flatMap((line) => resolveLineLongNoteUnits(line, opts).list)
    .filter((unit) => unit.isLongNote);
  expect(resolve().map(({ text }) => text)).toEqual(fixtures.thresholds.unit);
  expect(resolve({ ...v31Config, zhTriggerMode: 'char' }).filter(({ lang }) => lang === 'zh').map(({ text }) => text))
    .toEqual(fixtures.thresholds.charHan);
});

test('duet alignment, secondary vocals and non-empty inline translation priority', () => {
  const { rightAligned, backing, inlineLineStart, inlineTranslation } = fixtures.duet;
  const lines = parseTTML(readTtml(fixtures.samples[1].file));
  expect(lines.filter(({ alignment }) => alignment === 'right')).toHaveLength(rightAligned);
  expect(lines.filter(({ role }) => role === 'backing')).toHaveLength(backing);
  expect(lines.find((line) => line.startTime === inlineLineStart && line.role === 'lead')?.translation)
    .toBe(inlineTranslation);
});

test('layout exposes interlude dots at 4 s intro and 5 s between lines, with no outro', () => {
  const lines = parseTTML(readTtml(fixtures.samples[3].file));
  const settings = fixtures.interlude;
  const renderer = Object.assign(Object.create(LyricEngineGL.prototype) as LyricEngineGL, {
    lines, cssHeight: 750, contentLeftPx: 0, contentWidthPx: 380,
    stageLayout: { mobileTypography: true, showTranslation: false },
    measureCtx: { measureText: (text: string) => ({ width: Array.from(text).length * 15 }) },
    atlas: { build() {} },
    cachedManualGlowGlyphs: new Map(), interludeLineYs: [], interludeFocus: {}, playbackLayout: {},
  });
  renderer.relayout(config);

  const intervals: { start: number; end: number }[] = [];
  let latestEnd = 0;
  for (const [index, line] of lines.entries()) {
    const priorEnd = latestEnd;
    latestEnd = Math.max(latestEnd, line.endTime, ...line.syllables.map((token) => token.endTime));
    const intro = index === 0;
    if (line.startTime - priorEnd >= (intro ? settings.introMinSec : settings.betweenMinSec)) {
      intervals.push({ start: intro ? settings.introDelaySec : priorEnd + settings.betweenDelaySec,
        end: line.startTime - settings.exitLeadSec });
    }
  }
  expect(intervals).toHaveLength(settings.windows.length);
  intervals.forEach(({ start, end }, index) => {
    expect(start).toBeCloseTo(settings.windows[index][0], 9);
    expect(end).toBeCloseTo(settings.windows[index][1], 9);
  });
  for (const { start, end } of intervals) {
    expect(renderer.getPlaybackLayout(start - 0.001).interlude).toBeUndefined();
    expect(renderer.getPlaybackLayout(start + 0.001).interlude?.showStart).toBeCloseTo(start, 9);
    expect(renderer.getPlaybackLayout(end - 0.001).interlude?.showEnd).toBeCloseTo(end, 9);
    expect(renderer.getPlaybackLayout(end + 0.001).interlude).toBeUndefined();
  }
  for (const time of settings.probeTimes) {
    expect(Boolean(renderer.getPlaybackLayout(time).interlude))
      .toBe(intervals.some(({ start, end }) => time > start && time < end));
  }
  expect(Boolean(renderer.getPlaybackLayout(latestEnd + 8).interlude)).toBe(settings.outroDots);
});
