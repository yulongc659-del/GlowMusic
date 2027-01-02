import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, test, vi } from 'vitest';
import {
  buildLyricsCacheKey,
  fetchTextWithMirrors,
  racePrioritized,
  resetLyricsFetcherStateForTests,
  resolveAutoLyrics,
  setLyricsCacheDir,
} from '../../server/lyricsFetcher.mjs';
import {
  lyricsPrecision,
  parseFallbackLyrics,
  structuredLyricsToTtml,
} from '../../server/providers/fallbackParser.mjs';
import {
  convertLyricsWithScript,
  ensureChineseScriptLoaded,
  isPredominantlyJapaneseLyrics,
} from '../../src/core/lyrics/chineseScript';
import { fetchAutoLyrics } from '../../src/core/liveSync';

afterEach(() => {
  vi.restoreAllMocks();
  resetLyricsFetcherStateForTests();
});

describe('Audit Batch 2: Lyrics cache isolation, mirror validation, early return, error taxonomy, word parser & Japanese protection', () => {
  test('buildLyricsCacheKey isolates Studio vs Live editions even with identical title, artist, duration and no trackId', () => {
    const studioKey = buildLyricsCacheKey({
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      durationSec: 269,
      sourcePref: 'auto',
    });
    const liveAlbumKey = buildLyricsCacheKey({
      title: '晴天',
      artist: '周杰伦',
      album: '2004 无与伦比演唱会 (Live)',
      durationSec: 269,
      sourcePref: 'auto',
    });
    const liveTitleKey = buildLyricsCacheKey({
      title: '晴天 (Live)',
      artist: '周杰伦',
      album: '叶惠美',
      durationSec: 269,
      sourcePref: 'auto',
    });

    assert.notEqual(studioKey, liveAlbumKey, 'different album/live edition must not share cache key');
    assert.notEqual(studioKey, liveTitleKey, 'Live title tag must not collide with Studio cache key');
  });

  test('fetchTextWithMirrors rejects HTTP 200 HTML maintenance page and lets healthy sibling mirror win', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => {
      const u = String(url);
      if (u.includes('mirror-broken.test')) {
        return new Response('<!DOCTYPE html><html><body>502 Maintenance</body></html>', {
          status: 200,
          headers: { 'Content-Type': 'text/html; charset=utf-8' },
        });
      }
      if (u.includes('mirror-good.test')) {
        await new Promise((r) => setTimeout(r, 20));
        return new Response(JSON.stringify({ entries: [{ title: 'OK' }] }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      return new Response('not found', { status: 404 });
    });

    const jsonText = await fetchTextWithMirrors(
      ['https://mirror-broken.test/index.json', 'https://mirror-good.test/index.json'],
      3000,
      undefined,
      { expect: 'json' }
    );
    const parsed = JSON.parse(jsonText);
    assert.equal(parsed.entries[0].title, 'OK');
  });

  test('racePrioritized returns immediately on high-priority winner and aborts slow lower-priority sibling', async () => {
    let slowAborted = false;
    const t0 = Date.now();
    const raced = await racePrioritized(
      [
        async () => {
          await new Promise((r) => setTimeout(r, 15));
          return { sourceId: 'ttml', syllableSynced: true, content: '<tt><p>ok</p></tt>' };
        },
        async (sig) => {
          await new Promise((resolve) => {
            const timer = setTimeout(resolve, 4000);
            sig.addEventListener(
              'abort',
              () => {
                slowAborted = true;
                clearTimeout(timer);
                resolve();
              },
              { once: true }
            );
          });
          return null;
        },
      ],
      { isEarlyWinner: (v) => Boolean(v?.syllableSynced), graceWindowMs: 200 }
    );
    const elapsed = Date.now() - t0;
    assert.equal(raced.winnerIndex, 0);
    assert.ok(raced.winner?.syllableSynced);
    assert.equal(slowAborted, true, 'slow lower-priority task must be aborted');
    assert.ok(elapsed < 1000, `expected early return <1000ms, got ${elapsed}ms`);
  });

  test('resolveAutoLyrics distinguishes RATE_LIMITED (429), TEMPORARILY_UNAVAILABLE (503), and genuine NOT_FOUND', async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'glow-lyric-err-test-'));
    setLyricsCacheDir(tmpDir);
    try {
      // 1) Explicit LRCLIB 429 -> RATE_LIMITED with retryAfterSec
      vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
        return new Response('Too Many Requests', {
          status: 429,
          headers: { 'Retry-After': '45' },
        });
      });
      const rateRes = await resolveAutoLyrics({
        title: 'RateLimitedSong',
        artist: 'TestArtist',
        sourcePref: 'lrclib',
        force: true,
      });
      assert.equal(rateRes.found, false);
      assert.equal(rateRes.reason, 'RATE_LIMITED');
      assert.equal(rateRes.retryAfterSec, 45);

      // 2) Explicit LRCLIB 503 -> TEMPORARILY_UNAVAILABLE
      vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
        return new Response('Service Unavailable', { status: 503 });
      });
      const unavailRes = await resolveAutoLyrics({
        title: 'OutageSong',
        artist: 'TestArtist',
        sourcePref: 'lrclib',
        force: true,
      });
      assert.equal(unavailRes.found, false);
      assert.equal(unavailRes.reason, 'TEMPORARILY_UNAVAILABLE');

      // 3) Explicit LRCLIB clean empty 200 -> NOT_FOUND
      vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
        return new Response('[]', { status: 200, headers: { 'Content-Type': 'application/json' } });
      });
      const emptyRes = await resolveAutoLyrics({
        title: 'CleanEmptySong',
        artist: 'TestArtist',
        sourcePref: 'lrclib',
        force: true,
      });
      assert.equal(emptyRes.found, false);
      assert.equal(emptyRes.reason, 'NOT_FOUND');

      // 4) Frontend fetchAutoLyrics propagates 429 & 503 instead of turning them into NOT_FOUND
      vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
        new Response('rate limited', { status: 429, headers: { 'Retry-After': '12' } })
      );
      const client429 = await fetchAutoLyrics({ title: 'A', artist: 'B' });
      assert.equal(client429.reason, 'RATE_LIMITED');
      assert.equal(client429.retryAfterSec, 12);

      vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(new Response('bad gateway', { status: 503 }));
      const client503 = await fetchAutoLyrics({ title: 'A', artist: 'B' });
      assert.equal(client503.reason, 'TEMPORARILY_UNAVAILABLE');
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  test('parseFallbackLyrics tolerates slight early wordStart (-20ms), leading quotes, and serializes 男/女 duets to v1/v2', async () => {
    const yrc = [
      '[1000,2000](980,400)你(1400,600)好',
      '[3500,2000]“(3500,500)世(4000,600)界”',
      '[6000,2000](6000,300)男：(6300,600)晴(6900,600)天',
      '[8500,2000](8500,300)女：(8800,600)雨(9400,600)天',
    ].join('\n');

    const parsed = await parseFallbackLyrics({ format: 'yrc', content: yrc, language: 'zh' });
    assert.ok(parsed, 'parsed result should exist');
    assert.equal(lyricsPrecision(parsed), 3, 'word timings should survive -20ms jitter and leading quote');
    assert.ok(parsed.data[0].syllabus.length === 2);
    assert.ok(parsed.data[0].startTime <= 0.99, 'line start should clamp down to earliest word');
    assert.ok(parsed.data[1].syllabus.length === 2);
    assert.ok(parsed.data[1].syllabus[0].text.startsWith('“'));

    const ttml = structuredLyricsToTtml(parsed);
    assert.ok(ttml.includes('ttm:agent="v1"'), 'male line should emit v1');
    assert.ok(ttml.includes('ttm:agent="v2"'), 'female line should emit v2');
    assert.ok(!ttml.includes('>女：<'), 'duet prefix should be cleanly stripped from rendered lyric span');
  });

  test('convertLyricsWithScript protects pure-kanji lines in predominantly Japanese songs while converting Chinese translations', async () => {
    await ensureChineseScriptLoaded();
    const mkLine = (idx, text, translation) => ({
      id: `l-${idx}`,
      index: idx,
      startTime: idx * 3,
      endTime: idx * 3 + 2.5,
      role: 'lead',
      translation,
      syllables: [
        {
          id: `s-${idx}`,
          text,
          startTime: idx * 3,
          endTime: idx * 3 + 2.5,
          lang: 'zh',
        },
      ],
    });

    const jpLines = [
      mkLine(0, 'ありがとう君に会えて', '谢谢遇见你'),
      mkLine(1, '永遠の約束', '永远的约定'),
      mkLine(2, '約束', '约定'), // Pure kanji line inside Japanese song!
      mkLine(3, 'さよならは言わない', '不说再见'),
    ];

    assert.equal(isPredominantlyJapaneseLyrics(jpLines), true);
    const { lines: converted } = convertLyricsWithScript(jpLines, 'simplified');
    // Original pure-kanji Japanese line MUST remain '約束' (NOT converted to '约束')
    assert.equal(converted[2].syllables[0].text, '約束');
    // Also test traditional mode: Chinese translation converts while Japanese original stays intact
    const { lines: tradConverted } = convertLyricsWithScript(jpLines, 'traditional');
    assert.equal(tradConverted[2].syllables[0].text, '約束');
    assert.equal(tradConverted[0].translation, '謝謝遇見你');
    assert.equal(tradConverted[2].translation, '約定');
  });
});
