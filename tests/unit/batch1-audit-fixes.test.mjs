import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { withStore } from '../support/storage.mjs';
import { startBridgeServer } from '../../server/bridge.mjs';
import { verifyKugouAccount } from '../../server/kugouService.mjs';
import { fetchNeteaseUserLibraryOverview } from '../../server/neteaseService.mjs';
import { fetchQqUserLibraryOverview } from '../../server/qqService.mjs';

function sendRawHttp({ port, method = 'GET', reqPath = '/', headers = {}, chunks = [] }) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: '127.0.0.1',
        port,
        path: reqPath,
        method,
        headers,
      },
      (res) => {
        const bufs = [];
        res.on('data', (c) => bufs.push(Buffer.isBuffer(c) ? c : Buffer.from(c)));
        res.on('end', () => {
          resolve({
            status: res.statusCode || 0,
            headers: res.headers,
            text: Buffer.concat(bufs).toString('utf8'),
          });
        });
      }
    );
    req.on('error', reject);
    if (chunks.length === 0) {
      req.end();
      return;
    }
    let idx = 0;
    const writeNext = () => {
      if (idx >= chunks.length) {
        req.end();
        return;
      }
      req.write(chunks[idx++]);
      setTimeout(writeNext, 10);
    };
    writeNext();
  });
}

describe('Batch 1 Audit Fixes — Storage, Security, UTF-8 & Tri-Platform Sync', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it('L01: preserves >500 local library tracks on add, merge, and reload without silent eviction', async () => {
    const result = await withStore('library', async (store, _, reopen) => {
      const items = Array.from({ length: 650 }, (_, n) => ({
        id: `qq:track-${n}`,
        backend: 'qq',
        title: `Track ${n}`,
        artist: 'Artist',
        addedAt: 1000 + n,
      }));
      const imported = store.importLibraryBundle({ favorites: items }, 'replace');
      assert.equal(imported.ok, true);
      assert.equal(imported.totalFavorites, 650);

      store.setLocalLibraryTrack(
        { id: 'qq:track-650', backend: 'qq', title: 'Track 650', artist: 'Artist' },
        true
      );
      const reopened = await reopen();
      return reopened.loadLibraryState().favorites;
    });
    expect(result.length).toBe(651);
    expect(result.some((t) => t.id === 'qq:track-0')).toBe(true);
    expect(result.some((t) => t.id === 'qq:track-650')).toBe(true);
  });

  it('L02: merging legacy backup without starredKeys only stars incoming items, not existing library-only tracks', async () => {
    const state = await withStore('library', async (store, _, reopen) => {
      store.setLocalLibraryTrack(
        { id: 'qq:A', backend: 'qq', title: 'Existing Library Only', artist: 'A' },
        true
      );
      const res = store.importLibraryBundle(
        { favorites: [{ id: 'qq:B', backend: 'qq', title: 'Legacy Incoming', artist: 'B' }] },
        'merge'
      );
      assert.equal(res.ok, true);
      return (await reopen()).loadLibraryState();
    });
    expect(state.favorites.map((t) => t.id).sort()).toEqual(['qq:A', 'qq:B']);
    expect(state.starredKeys).toEqual(['qq:B']);
  });

  it('L03: importLibraryBundle recovers from corrupt JSON while preserving raw damaged bytes in .bak', async () => {
    const { backupExists, backupContent, restoredCount } = await withStore(
      'library',
      async (store, filename, reopen) => {
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        const corruptRaw = '{"favorites": [BROKEN';
        fs.writeFileSync(filename, corruptRaw, 'utf8');
        store.loadLibraryState();

        // Normal writes still refuse to overwrite corrupt JSON
        expect(() =>
          store.setLocalLibraryTrack({ id: 'qq:1', backend: 'qq', title: 'T' }, true)
        ).toThrow(/corrupt/i);

        // Explicit backup import archives the corrupt bytes and restores cleanly
        const imported = store.importLibraryBundle(
          { favorites: [{ id: 'qq:restored', backend: 'qq', title: 'Restored', artist: 'X' }] },
          'replace'
        );
        expect(imported.ok).toBe(true);

        const dir = path.dirname(filename);
        const bakFiles = fs
          .readdirSync(dir)
          .filter((name) => name.startsWith(path.basename(filename) + '.corrupt.'));
        const reopened = await reopen();
        return {
          backupExists: bakFiles.length >= 1,
          backupContent: bakFiles[0] ? fs.readFileSync(path.join(dir, bakFiles[0]), 'utf8') : '',
          restoredCount: reopened.loadLibraryState().favorites.length,
        };
      }
    );
    expect(backupExists).toBe(true);
    expect(backupContent).toBe('{"favorites": [BROKEN');
    expect(restoredCount).toBe(1);
  });

  it('L10: normalizes iOS 4-segment strictKeys on library backup import', async () => {
    const stars = await withStore('library', async (store, _, reopen) => {
      const res = store.importLibraryBundle(
        {
          favorites: [{ id: 'qq:001ABC', backend: 'qq', title: 'Song', artist: 'Jay' }],
          starredKeys: [
            'qq:song_mid::001ABC',
            'netease:song_id::186016',
            'kugou:hash::ABCDEF',
            'itunes:catalog_id:cn:1721464893',
          ],
        },
        'replace'
      );
      expect(res.ok).toBe(true);
      return (await reopen()).loadLibraryState().starredKeys;
    });
    expect(stars).toEqual([
      'qq:001ABC',
      'netease:ne:186016',
      'kugou:abcdef',
      'itunes:1721464893',
    ]);
  });

  it('P0-2 & E01: bridge blocks sibling dir traversal, rejects cross-site POST CSRF, and decodes split UTF-8 chunks cleanly', async () => {
    const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'glow-bridge-test-'));
    const dataDir = path.join(tmpRoot, 'data');
    const staticDir = path.join(tmpRoot, 'dist');
    const siblingSecretDir = path.join(tmpRoot, 'dist-secret');
    fs.mkdirSync(dataDir, { recursive: true });
    fs.mkdirSync(staticDir, { recursive: true });
    fs.mkdirSync(siblingSecretDir, { recursive: true });
    fs.writeFileSync(path.join(staticDir, 'index.html'), '<html>ok</html>', 'utf8');
    fs.writeFileSync(path.join(siblingSecretDir, 'secret.txt'), 'TOP_SECRET', 'utf8');

    const srv = await startBridgeServer({
      port: 0,
      host: '127.0.0.1',
      dataDir,
      staticDir,
      disableSmtcWorker: true,
    });

    try {
      // 1) Sibling directory prefix traversal must be rejected (404, never leaks TOP_SECRET)
      const trav = await sendRawHttp({
        port: srv.port,
        method: 'GET',
        reqPath: '/..%2Fdist-secret%2Fsecret.txt',
      });
      expect(trav.status).toBe(404);
      expect(trav.text).not.toContain('TOP_SECRET');

      // 2) Cross-site POST CSRF with foreign Origin must return 403
      const csrfOrigin = await sendRawHttp({
        port: srv.port,
        method: 'POST',
        reqPath: '/api/settings',
        headers: {
          Origin: 'https://evil.example',
          'Content-Type': 'text/plain',
        },
        chunks: [Buffer.from('{"storefront":"us"}', 'utf8')],
      });
      expect(csrfOrigin.status).toBe(403);

      // 3) Cross-site POST via Sec-Fetch-Site: cross-site must also return 403
      const csrfSecFetch = await sendRawHttp({
        port: srv.port,
        method: 'POST',
        reqPath: '/api/settings',
        headers: {
          'Sec-Fetch-Site': 'cross-site',
          'Content-Type': 'application/json',
        },
        chunks: [Buffer.from('{"storefront":"jp"}', 'utf8')],
      });
      expect(csrfSecFetch.status).toBe(403);

      // 4) E01: UTF-8 Chinese characters split mid-character across TCP chunks must decode without U+FFFD
      const payloadBuf = Buffer.from(
        JSON.stringify({
          track: { id: 'qq:utf8-1', backend: 'qq', title: '青蓝夜色', artist: '测试歌手' },
        }),
        'utf8'
      );
      const qingIdx = payloadBuf.indexOf(Buffer.from('青', 'utf8'));
      expect(qingIdx).toBeGreaterThan(0);
      const chunk1 = payloadBuf.subarray(0, qingIdx + 1); // cut right after byte 1 of 3-byte '青'
      const chunk2 = payloadBuf.subarray(qingIdx + 1);
      const utf8Resp = await sendRawHttp({
        port: srv.port,
        method: 'POST',
        reqPath: '/api/library/recent',
        headers: {
          'Content-Type': 'application/json',
          'Content-Length': String(payloadBuf.length),
        },
        chunks: [chunk1, chunk2],
      });
      expect(utf8Resp.status).toBe(200);
      const parsed = JSON.parse(utf8Resp.text);
      expect(parsed.ok).toBe(true);
      expect(parsed.recent[0].title).toBe('青蓝夜色');
      expect(parsed.recent[0].title).not.toContain('\uFFFD');

      // 5) Oversized POST returns clean HTTP 413 JSON instead of ECONNRESET
      const hugeBuf = Buffer.from(JSON.stringify({ pad: 'x'.repeat(300 * 1024) }), 'utf8');
      const tooLargeResp = await sendRawHttp({
        port: srv.port,
        method: 'POST',
        reqPath: '/api/settings',
        headers: {
          'Content-Type': 'application/json',
          'Content-Length': String(hugeBuf.length),
        },
        chunks: [hugeBuf],
      });
      expect(tooLargeResp.status).toBe(413);
      expect(JSON.parse(tooLargeResp.text).ok).toBe(false);
    } finally {
      await srv.close();
      fs.rmSync(tmpRoot, { recursive: true, force: true });
    }
  });

  it('P0-4: NetEase liked playlist with removed/grayed tracks still resolves as coverage=complete', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async (url) => {
        const s = String(url);
        if (s.includes('/api/user/playlist')) {
          return new Response(
            JSON.stringify({
              code: 200,
              playlist: [{ id: 10001, name: '我喜欢的音乐', specialType: 5, trackCount: 2, creator: { userId: 42 } }],
            }),
            { status: 200 }
          );
        }
        if (s.includes('/api/song/like/get')) {
          return new Response(JSON.stringify({ code: 200, ids: [101, 102] }), { status: 200 });
        }
        if (s.includes('/api/v3/song/detail')) {
          // Track 102 is grayed/removed upstream -> only 101 returned
          return new Response(
            JSON.stringify({
              code: 200,
              songs: [{ id: 101, name: 'Valid Song', ar: [{ id: 1, name: 'Singer' }], al: { id: 10, name: 'Album' }, dt: 200000 }],
              privileges: [{ id: 101, maxbr: 999000 }],
            }),
            { status: 200 }
          );
        }
        return new Response('{}', { status: 404 });
      })
    );

    const overview = await fetchNeteaseUserLibraryOverview('42', 'MUSIC_U=validtoken1234567890');
    expect(overview.coverage).toBe('complete');
    expect(overview.likedTracks).toHaveLength(1);
    expect(overview.likedSongKeys).toEqual(['netease:song_id:101', 'netease:song_id:102']);
  });

  it('L09: QQ contradictory empty page (0 of 200 expected) is reported as partial, never complete', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async (url, init) => {
        const s = String(url);
        const bodyText = String(init?.body || '');
        if (s.includes('musicu.fcg') && bodyText.includes('GetPlaylistBase')) {
          return new Response(
            JSON.stringify({ req: { code: 0, data: { map_playlist: { '201': { tid: '777888' } } } } }),
            { status: 200 }
          );
        }
        if (s.includes('musicu.fcg') && bodyText.includes('uniform_get_Dissinfo')) {
          return new Response(
            JSON.stringify({ pl: { code: 0, data: { total_song_num: 200, songlist: [] } } }),
            { status: 200 }
          );
        }
        return new Response(JSON.stringify({ code: 0, data: {} }), { status: 200 });
      })
    );

    const overview = await fetchQqUserLibraryOverview('uin=123456; qm_keyst=validkey12345');
    expect(overview.coverage).toBe('partial');
  });

  it('P0-5: verifyKugouAccount rejects invalid/expired Kugou tokens instead of returning loggedIn=true', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () =>
        new Response(JSON.stringify({ status: 0, error_code: 20018, error: 'token expired' }), {
          status: 200,
        })
      )
    );

    const res = await verifyKugouAccount(
      { token: 'bad-token', userid: '12345', nickname: 'Test', avatarUrl: '', dfid: '-' },
      { strict: true }
    );
    expect(res.loggedIn).toBe(false);
  });

  it('QQ 64-bit WeChat wxuin preserves exact 19-digit integer in GetPlaylistBase without float64 rounding', async () => {
    const exactWxUin = '1152921504772346391';
    let capturedBody = '';
    vi.stubGlobal(
      'fetch',
      vi.fn(async (url, init) => {
        const s = String(url);
        const bodyText = String(init?.body || '');
        if (s.includes('musicu.fcg') && bodyText.includes('GetPlaylistBase')) {
          capturedBody = bodyText;
          return new Response(
            '{"req":{"code":0,"data":{"map_playlist":{"201":{"tid":8888777766665555123}}}}}',
            { status: 200 }
          );
        }
        if (s.includes('musicu.fcg') && bodyText.includes('uniform_get_Dissinfo')) {
          expect(bodyText).toContain('"disstid":8888777766665555123');
          return new Response(
            JSON.stringify({
              pl: {
                code: 0,
                data: {
                  total_song_num: 1,
                  songlist: [
                    {
                      mid: '001TestMid',
                      name: '晴天',
                      singer: [{ name: '周杰伦', mid: '0025NhlN2yWrP4' }],
                      album: { name: '叶惠美', mid: '000MkMni19ClKG' },
                      interval: 269,
                    },
                  ],
                },
              },
            }),
            { status: 200 }
          );
        }
        return new Response(JSON.stringify({ code: 0, data: {} }), { status: 200 });
      })
    );

    const overview = await fetchQqUserLibraryOverview(
      `uin=${exactWxUin}; musicid=${exactWxUin}; qm_keyst=W_X_testkey123; tmeLoginType=1`
    );
    expect(capturedBody).toContain(`"uin":${exactWxUin}`);
    expect(overview.likedContainerId).toBe('8888777766665555123');
    expect(overview.likedTracks).toHaveLength(1);
    expect(overview.coverage).toBe('complete');
  });
});
