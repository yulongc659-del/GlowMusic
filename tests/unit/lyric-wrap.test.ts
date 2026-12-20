import { strict as assert } from 'node:assert';
import { test } from 'vitest';
import { applyEffectWrapGrouping, wrapLyricRows } from '../../src/renderer/LyricEngineGL';
import { resolveLineLongNoteUnits } from '../../src/core/engine/longNote';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import type { LyricLine, LyricSyllable } from '../../src/core/lyrics/types';
import type { ManualGlowGlyphs } from '../../src/core/lyrics/manualGlow';

function makeCharSpan(syl: LyricSyllable, charWidth: number, trailSpace = 0) {
  const chars = Array.from(syl.text).map((ch, idx) => ({
    char: ch,
    han: /\p{Script=Han}/u.test(ch),
    offsetX: idx * charWidth,
    advance: charWidth,
    startTime: syl.startTime,
    endTime: syl.endTime,
    indexInSyllable: idx,
    ordinaryLiftUnitIndex: -1,
  }));
  return {
    syl,
    width: chars.length * charWidth,
    trailSpace,
    chars,
  };
}

function buildChineseLineGroups(
  text: string,
  durations: number[],
  charWidth = 34,
  spaceWidth = 7
) {
  const syllables: LyricSyllable[] = [];
  let t = 0;
  const rawChars = Array.from(text);
  const groups: { englishWord: boolean; items: ReturnType<typeof makeCharSpan>[] }[] = [];

  for (let i = 0; i < rawChars.length; i++) {
    const ch = rawChars[i];
    if (ch === ' ') {
      if (syllables.length) syllables[syllables.length - 1].hasTrailingSpace = true;
      if (groups.length) groups[groups.length - 1].items[0].trailSpace = spaceWidth;
      continue;
    }
    const dur = durations[syllables.length] ?? 0.25;
    const syl: LyricSyllable = {
      id: `s-${syllables.length}`,
      text: ch,
      startTime: t,
      endTime: t + dur,
      hasTrailingSpace: false,
      lang: 'zh',
    };
    t += dur;
    syllables.push(syl);
    groups.push({ englishWord: false, items: [makeCharSpan(syl, charWidth, 0)] });
  }

  const line: LyricLine = {
    id: 'line-0',
    startTime: 0,
    endTime: t,
    syllables,
    role: 'lead',
  };
  return { line, groups };
}

function rowStrings(rows: ReturnType<typeof wrapLyricRows>): string[] {
  return rows.map((row) =>
    row.items
      .map((item) => item.chars.map((c) => c.char).join('') + (item.trailSpace > 0 ? ' ' : ''))
      .join('')
      .trim()
  );
}

test('pushOut avoids lonely single CJK orphan at space boundary and without space', () => {
  // 10 CJK + space = 347pt <= 355pt, leaving lonely "你" on row 2 without pushOut
  const { groups } = buildChineseLineGroups('天青色等烟雨 而我在等你', Array(11).fill(0.2));
  const rows = wrapLyricRows(groups, 355, () => 0, Infinity);
  assert.deepEqual(rowStrings(rows), ['天青色等烟雨', '而我在等你']);

  // No space: 11 chars = 374pt <= 376pt, 12th char "逸" alone -> pushes "飘" down to form "飘逸"
  const { groups: noSpaceGroups } = buildChineseLineGroups('在瓶底书汉隶仿前朝的飘逸', Array(12).fill(0.2));
  const rowsNoSpace = wrapLyricRows(noSpaceGroups, 376, () => 0, Infinity);
  assert.deepEqual(rowStrings(rowsNoSpace), ['在瓶底书汉隶仿前朝的', '飘逸']);
});

test('manual effect phrase wraps as an atomic unit instead of splitting across rows', () => {
  // On 338pt width, greedy wrap puts "天青色等烟雨 而我在" (313pt) + "等你" (68pt)
  // When "而我在等你" is manually marked, the entire glowing phrase moves cleanly onto row 2.
  const { line, groups } = buildChineseLineGroups('天青色等烟雨 而我在等你', Array(11).fill(0.2));
  const manual: ManualGlowGlyphs = new Map(
    line.syllables.slice(6).map((syl) => [syl, true] as const)
  );
  const effectGroups = applyEffectWrapGrouping(groups, 338, new Map(), manual, () => 0);
  const rows = wrapLyricRows(effectGroups, 338, () => 0, Infinity);
  assert.deepEqual(rowStrings(rows), ['天青色等烟雨', '而我在等你']);
});

test('automatic long-note phrase wraps as an atomic unit instead of splitting across rows', () => {
  // Make "而我在等你" (indices 6..10) trigger an automatic 5-char long-note unit (5 * 0.8s = 4.0s >= 3.60s)
  const durations = [0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.8, 0.8, 0.8, 0.8, 0.8];
  const { line, groups } = buildChineseLineGroups('天青色等烟雨 而我在等你', durations);
  const resolved = resolveLineLongNoteUnits(line, { ...DEFAULT_ENGINE_CONFIG, zhTriggerMode: 'unit' });
  const qualified = resolved.list.filter((u) => u.isLongNote);
  assert.equal(qualified.length, 1);
  assert.equal(qualified[0].text, '而我在等你');

  const effectGroups = applyEffectWrapGrouping(groups, 338, resolved.map, undefined, () => 0);
  const rows = wrapLyricRows(effectGroups, 338, () => 0, Infinity);
  assert.deepEqual(rowStrings(rows), ['天青色等烟雨', '而我在等你']);
});

test('pushOut avoids single short English orphan word on final row', () => {
  const words = ['On', 'my', 'skin', 'you', 'left', 'your', 'mark'];
  const groups = words.map((w, idx) => {
    const syl: LyricSyllable = {
      id: `en-${idx}`,
      text: w,
      startTime: idx * 0.3,
      endTime: (idx + 1) * 0.3,
      hasTrailingSpace: idx < words.length - 1,
      lang: 'en',
    };
    return {
      englishWord: true,
      items: [makeCharSpan(syl, 18, idx < words.length - 1 ? 8 : 0)],
    };
  });
  // First 6 words = 2+2+4+3+4+4 = 19 chars * 18 + 5 * 8 = 342 + 40 = 382pt <= 390pt -> leaves "mark" alone (72pt < 30% of 390pt)
  const rows = wrapLyricRows(groups, 390, () => 0, Infinity);
  assert.deepEqual(rowStrings(rows), ['On my skin you left', 'your mark']);
});

test('full-line manual glow wider than maxWidth still wraps cleanly without overflowing', () => {
  const { line, groups } = buildChineseLineGroups('天青色等烟雨 而我在等你', Array(11).fill(0.2));
  const manual: ManualGlowGlyphs = new Map(line.syllables.map((syl) => [syl, true] as const));
  const effectGroups = applyEffectWrapGrouping(groups, 338, new Map(), manual, () => 0);
  const rows = wrapLyricRows(effectGroups, 338, () => 0, Infinity);
  assert.equal(rows.length, 2);
  assert.ok(rows[0].totalWidth <= 338);
  assert.ok(rows[1].totalWidth <= 338);
});
