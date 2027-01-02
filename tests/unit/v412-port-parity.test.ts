import { strict as assert } from 'node:assert';
import { describe, test } from 'vitest';
import {
  INTERLUDE_THRESHOLD_SEC,
  LYRICS_ENTER_INITIAL_OFFSET_Y,
  backdropEnvironmentTargets,
  evalCubicBezier,
  sampleInterludeDots,
  sampleLyricsLayerTransition,
  type InterludeSegment,
} from '../../src/renderer/backdropInterludeMath';
import { inferMatchedLyricSource } from '../../src/core/liveSync';
import {
  convertChineseScript,
  convertLyricsWithScript,
  ensureChineseScriptLoaded,
  nextChineseScriptMode,
} from '../../src/core/lyrics/chineseScript';

describe('v4.1.2 WebGL2 backdrop, interlude 3-dot, and lyric menu parity', () => {
  test('evalCubicBezier matches boundaries and ease-out acceleration', () => {
    assert.equal(evalCubicBezier(0.0, 0.0, 0.3, 1.0, 0), 0);
    assert.equal(evalCubicBezier(0.0, 0.0, 0.3, 1.0, 1), 1);
    const mid = evalCubicBezier(0.0, 0.0, 0.3, 1.0, 0.5);
    assert.ok(mid > 0.72 && mid < 0.92, `ease-out at 0.5 should be front-loaded, got ${mid}`);
    // Monotonic check
    let prev = 0;
    for (let i = 1; i <= 10; i++) {
      const cur = evalCubicBezier(0.42, 0.0, 0.58, 1.0, i / 10);
      assert.ok(cur >= prev - 1e-6);
      prev = cur;
    }
  });

  test('backdropEnvironmentTargets matches 2x2 iOS v4.1 orientation/mode table', () => {
    const pCover = backdropEnvironmentTargets(false, 0);
    assert.ok(Math.abs(pCover.satScale - 1.0) < 1e-6);
    assert.equal(pCover.blurRadius, 160);

    const pLyrics = backdropEnvironmentTargets(false, 1);
    assert.ok(Math.abs(pLyrics.satScale - 2.0 / 2.4) < 1e-6);
    assert.equal(pLyrics.blurRadius, 85);

    const lCover = backdropEnvironmentTargets(true, 0);
    assert.ok(Math.abs(lCover.satScale - 2.9 / 2.4) < 1e-6);
    assert.equal(lCover.blurRadius, 200);

    const lLyrics = backdropEnvironmentTargets(true, 1);
    assert.ok(Math.abs(lLyrics.satScale - 1.0) < 1e-6);
    assert.equal(lLyrics.blurRadius, 120);
  });

  test('sampleLyricsLayerTransition applies asymmetric enter delay/settle and rapid exit', () => {
    // During the 0.10s enter delay, alpha stays at startAlpha while offset already begins settling
    const atDelay = sampleLyricsLayerTransition(true, 0.08, 0, LYRICS_ENTER_INITIAL_OFFSET_Y);
    assert.equal(atDelay.alpha, 0);
    assert.ok(atDelay.offsetY < LYRICS_ENTER_INITIAL_OFFSET_Y && atDelay.offsetY > 0);

    // Completed enter at 0.30s -> alpha=1, offsetY=0
    const enterDone = sampleLyricsLayerTransition(true, 0.31, 0, LYRICS_ENTER_INITIAL_OFFSET_Y);
    assert.equal(enterDone.alpha, 1);
    assert.equal(enterDone.offsetY, 0);

    // Exit clears completely by 0.10s with 0.0s delay
    const exitMid = sampleLyricsLayerTransition(false, 0.05, 1, 0);
    assert.ok(exitMid.alpha > 0.1 && exitMid.alpha < 0.9);
    const exitDone = sampleLyricsLayerTransition(false, 0.1, 1, 0);
    assert.equal(exitDone.alpha, 0);
  });

  test('sampleInterludeDots enforces >7.0s threshold, off-center expansion, sequential charging, and 1.8s cue pulse', () => {
    assert.equal(INTERLUDE_THRESHOLD_SEC, 7.0);
    const interlude: InterludeSegment = {
      previousLineIndex: -1,
      nextLineIndex: 0,
      startTime: 0,
      endTime: 12.0,
      showStart: 0,
      showEnd: 11.7,
    };

    // Outside active range returns empty
    assert.deepEqual(sampleInterludeDots(11.75, interlude, 40, 200, false), []);

    // Sequential charging after 1.0s buffer: dot 0 brighter than dot 2 mid-interlude
    const mid = sampleInterludeDots(4.0, interlude, 40, 200, false);
    assert.equal(mid.length, 3);
    assert.ok(mid[0].alpha > mid[2].alpha, 'dot 0 should charge ahead of dot 2');

    // Widescreen uses 15pt base vs 12pt portrait
    const wide = sampleInterludeDots(4.0, interlude, 40, 200, true);
    assert.ok(wide[1].size > mid[1].size * 1.2);

    // Pre-vocal cue peak at endTime - 0.8s (= 11.2s): groupScale ~ 1.2x, off-center anchor expands outward
    const cuePeak = sampleInterludeDots(11.19, interlude, 40, 200, false);
    assert.equal(cuePeak.length, 3);
    assert.ok(cuePeak[1].scale > 1.18, `expected peak cue scale near 1.2x, got ${cuePeak[1].scale}`);
    const baseSpan = 2 * (12 + 8);
    const expandedSpan = cuePeak[2].centerX - cuePeak[0].centerX;
    assert.ok(expandedSpan > baseSpan, 'off-center anchor should expand dot spacing when scale > 1');

    // Shrink & fade tail at 11.45s
    const tail = sampleInterludeDots(11.45, interlude, 40, 200, false);
    assert.equal(tail.length, 3);
    assert.ok(tail[1].scale < 0.35, `expected shrunk tail scale, got ${tail[1].scale}`);
    assert.ok(tail[1].alpha < 0.65, `expected fading tail alpha, got ${tail[1].alpha}`);
  });

  test('inferMatchedLyricSource detects all supported lyric providers accurately', () => {
    assert.equal(inferMatchedLyricSource('ttml', 'LunaBeat TTML (精校逐字)'), 'ttml');
    assert.equal(inferMatchedLyricSource('', 'AMLL TTML'), 'ttml');
    assert.equal(inferMatchedLyricSource('qq', 'QQ 音乐 QRC'), 'qq');
    assert.equal(inferMatchedLyricSource('', '酷狗 KRC 逐字'), 'kugou');
    assert.equal(inferMatchedLyricSource('netease', '网易云 YRC'), 'netease');
    assert.equal(inferMatchedLyricSource('', '汽水音乐逐字'), 'soda');
    assert.equal(inferMatchedLyricSource('lrclib', 'LRCLIB'), 'lrclib');
    assert.equal(inferMatchedLyricSource('', '未知来源'), null);
  });

  test('Chinese script toggle cycles original -> traditional -> simplified and converts lyrics cleanly', async () => {
    assert.equal(nextChineseScriptMode('original'), 'traditional');
    assert.equal(nextChineseScriptMode('traditional'), 'simplified');
    assert.equal(nextChineseScriptMode('simplified'), 'original');

    await ensureChineseScriptLoaded();
    assert.equal(
      convertChineseScript('为什么这世界 越来越邋遢', 'traditional'),
      '為什麼這世界 越來越邋遢'
    );
    assert.equal(
      convertChineseScript('為什麼這世界 越來越邋遢', 'simplified'),
      '为什么这世界 越来越邋遢'
    );

    const sampleLine = {
      id: 'l0',
      index: 0,
      startTime: 0,
      endTime: 3,
      role: 'lead' as const,
      syllables: [
        { id: 's0', text: '为', startTime: 0, endTime: 0.5, lang: 'zh' as const, hasTrailingSpace: false },
        { id: 's1', text: '什', startTime: 0.5, endTime: 1.0, lang: 'zh' as const, hasTrailingSpace: false },
        { id: 's2', text: '么', startTime: 1.0, endTime: 1.5, lang: 'zh' as const, hasTrailingSpace: false },
        { id: 's3', text: '这', startTime: 1.5, endTime: 2.0, lang: 'zh' as const, hasTrailingSpace: false },
        { id: 's4', text: '世', startTime: 2.0, endTime: 2.5, lang: 'zh' as const, hasTrailingSpace: false },
        { id: 's5', text: '界', startTime: 2.5, endTime: 3.0, lang: 'zh' as const, hasTrailingSpace: false },
      ],
    };
    const { lines } = convertLyricsWithScript([sampleLine], 'traditional');
    assert.equal(lines[0].syllables.map((s) => s.text).join(''), '為什麼這世界');
  });
});
