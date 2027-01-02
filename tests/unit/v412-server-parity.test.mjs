import { strict as assert } from 'node:assert';
import { afterEach, describe, test, vi } from 'vitest';
import {
  fallbackAppleStorefronts,
  normalizeMatchToken,
  selectBestItunesArtistCandidate,
} from '../../server/catalogProfileHelpers.mjs';
import {
  extractMediaMidFromQqFilename,
  fetchQqUserLibraryOverview,
  resolveQqStream,
} from '../../server/qqService.mjs';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('v4.1.2 server parity: script normalization, QQ batch vkey & media_mid recovery, pagination retry', () => {
  test('normalizeMatchToken unifies Traditional and Simplified Chinese and strips punctuation', () => {
    assert.equal(normalizeMatchToken('周杰倫'), normalizeMatchToken('周杰伦'));
    assert.equal(normalizeMatchToken('葉惠美 (2003)'), normalizeMatchToken('叶惠美2003'));
  });

  test('selectBestItunesArtistCandidate prefers official artist with primaryGenreName over genreless knockoff', () => {
    const rows = [
      { artistId: 999, artistName: '周杰伦', primaryGenreName: '' },
      { artistId: 300117743, artistName: '周杰倫', primaryGenreName: 'Mandopop' },
    ];
    const picked = selectBestItunesArtistCandidate(rows, '周杰伦');
    assert.equal(picked?.artistId, 300117743);

    const noUnrelated = selectBestItunesArtistCandidate(
      [{ artistId: 123, artistName: 'Totally Unrelated', primaryGenreName: 'Pop' }],
      '周杰伦',
      { allowUnrelatedFallback: false }
    );
    assert.equal(noUnrelated, null);
  });

  test('fallbackAppleStorefronts preserves primary first without duplicates', () => {
    assert.deepEqual(fallbackAppleStorefronts('us'), ['us', 'hk', 'tw', 'cn', 'jp', 'kr', 'sg']);
    assert.deepEqual(fallbackAppleStorefronts('hk'), ['hk', 'tw', 'cn', 'us', 'jp', 'kr', 'sg']);
  });

  test('extractMediaMidFromQqFilename parses known QQ prefixes and rejects malformed strings', () => {
    assert.equal(extractMediaMidFromQqFilename('F000003OUlho2HcRHC.flac'), '003OUlho2HcRHC');
    assert.equal(extractMediaMidFromQqFilename('C400001RealMediaMid9.m4a'), '001RealMediaMid9');
    assert.equal(extractMediaMidFromQqFilename('XXXX003OUlho2HcRHC.mp3'), null);
    assert.equal(extractMediaMidFromQqFilename('M500short.mp3'), null);
  });

  test('resolveQqStream batches quality tiers into 1 request, collects backupUrls, and prevents tier mislabeling', async () => {
    let fetchCalls = 0;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (_url, init) => {
      fetchCalls += 1;
      const parsed = JSON.parse(String(init?.body || '{}'));
      const filenames = parsed?.req_0?.param?.filename || [];
      assert.equal(filenames.length, 4, 'flac quality should batch all 4 tiers in 1 roundtrip');
      return new Response(
        JSON.stringify({
          req_0: {
            code: 0,
            data: {
              sip: ['http://ws.stream.qqmusic.qq.com/', 'https://isure.stream.qqmusic.qq.com/'],
              midurlinfo: [
                // Intentionally omit F000 purl and return M800 at index 0 to verify strict prefix matching
                { filename: 'M800003OUlho2HcRHC.mp3', purl: 'M800003OUlho2HcRHC.mp3?vkey=abc' },
                { filename: 'M500003OUlho2HcRHC.mp3', purl: 'M500003OUlho2HcRHC.mp3?vkey=def' },
              ],
            },
          },
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } }
      );
    });

    const stream = await resolveQqStream('003OUlho2HcRHC', '', 'flac', 'uin=10001; qm_keyst=Q_H_L_1234567890');
    assert.equal(fetchCalls, 1);
    assert.equal(stream.ext, 'mp3');
    assert.equal(stream.qualityLabel, 'HQ 320k');
    assert.equal(stream.url, 'https://ws.stream.qqmusic.qq.com/M800003OUlho2HcRHC.mp3?vkey=abc');
    assert.deepEqual(stream.backupUrls, [
      'https://isure.stream.qqmusic.qq.com/M800003OUlho2HcRHC.mp3?vkey=abc',
    ]);
  });

  test('resolveQqStream probes real media_mid and upgrades to lossless FLAC when playlist item lacked media_mid', async () => {
    const requestedFilenames = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (_url, init) => {
      const parsed = JSON.parse(String(init?.body || '{}'));
      const fns = parsed?.req_0?.param?.filename;
      requestedFilenames.push(fns || null);
      if (Array.isArray(fns) && fns[0]?.includes('001SongMidOnly')) {
        // Initial batch using songMid fails
        return new Response(
          JSON.stringify({ req_0: { code: 0, data: { sip: ['https://ws.stream.qqmusic.qq.com/'], midurlinfo: [] } } }),
          { status: 200 }
        );
      }
      if (!fns) {
        // Probe without filename returns real media_mid in info.filename
        return new Response(
          JSON.stringify({
            req_0: {
              code: 0,
              data: {
                sip: ['https://ws.stream.qqmusic.qq.com/'],
                midurlinfo: [{ filename: 'C400009TrueMediaMid.m4a', purl: 'C400009TrueMediaMid.m4a?vkey=m4a' }],
              },
            },
          }),
          { status: 200 }
        );
      }
      if (Array.isArray(fns) && fns[0] === 'F000009TrueMediaMid.flac') {
        return new Response(
          JSON.stringify({
            req_0: {
              code: 0,
              data: {
                sip: ['https://ws.stream.qqmusic.qq.com/'],
                midurlinfo: [{ filename: 'F000009TrueMediaMid.flac', purl: 'F000009TrueMediaMid.flac?vkey=flac' }],
              },
            },
          }),
          { status: 200 }
        );
      }
      return new Response(JSON.stringify({ req_0: { code: 0, data: { midurlinfo: [] } } }), { status: 200 });
    });

    const stream = await resolveQqStream('001SongMidOnly', '', 'flac', 'uin=10001; qm_keyst=Q_H_L_1234567890');
    assert.equal(stream.ext, 'flac');
    assert.equal(stream.qualityLabel, '无损 FLAC');
    assert.ok(stream.url.includes('F000009TrueMediaMid.flac'));
    assert.ok(requestedFilenames.includes(null), 'should have probed filename-less endpoint to discover media_mid');
  });

  test('fetchQqUserLibraryOverview reuses cached fallbackLikedDisstid and shrinks pageSize on transient page failure', async () => {
    let page2Attempts = 0;
    const observedSongNums = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (url, init) => {
      const urlStr = String(url);
      if (urlStr.includes('musicu.fcg')) {
        const rawBody = String(init?.body || '{}');
        if (rawBody.includes('GetPlaylistBase')) {
          return new Response(JSON.stringify({ req: { code: 0, data: {} } }), { status: 200 });
        }
        if (rawBody.includes('uniform_get_Dissinfo')) {
          const parsed = JSON.parse(rawBody);
          const begin = parsed?.pl?.param?.song_begin || 0;
          const num = parsed?.pl?.param?.song_num || 0;
          observedSongNums.push({ begin, num });
          if (begin === 0) {
            const list = Array.from({ length: 300 }, (_, i) => ({
              mid: `mid_${i}`,
              name: `Song ${i}`,
              singer: [{ name: 'Artist' }],
              album: { mid: 'alb', name: 'Alb' },
              interval: 200,
            }));
            return new Response(
              JSON.stringify({ pl: { code: 0, data: { total_song_num: 350, songlist: list } } }),
              { status: 200 }
            );
          }
          page2Attempts += 1;
          if (page2Attempts === 1) {
            return new Response(JSON.stringify({ pl: { code: -100, data: {} } }), { status: 200 });
          }
          const tail = Array.from({ length: 50 }, (_, i) => ({
            mid: `mid_${300 + i}`,
            name: `Song ${300 + i}`,
            singer: [{ name: 'Artist' }],
            album: { mid: 'alb', name: 'Alb' },
            interval: 200,
          }));
          return new Response(
            JSON.stringify({ pl: { code: 0, data: { total_song_num: 350, hasmore: 0, songlist: tail } } }),
            { status: 200 }
          );
        }
      }
      // Legacy endpoints return empty so fallbackLikedDisstid must kick in
      return new Response(JSON.stringify({ code: 0, data: {} }), { status: 200 });
    });

    const overview = await fetchQqUserLibraryOverview(
      'uin=1152921504772346391; qm_keyst=Q_H_L_1234567890',
      5000,
      '9123456789012345678'
    );
    assert.equal(overview.likedContainerId, '9123456789012345678');
    assert.equal(overview.likedTracks.length, 350);
    assert.equal(overview.coverage, 'complete');
    assert.equal(observedSongNums[0].num, 300);
    assert.equal(page2Attempts, 2, 'second page should retry once after transient code -100');
  });
});
