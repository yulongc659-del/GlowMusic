import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, test, vi } from 'vitest';
import { resolveCachedStream, scoreTrackCandidate, startBridgeServer } from '../../server/bridge.mjs';
import { isQqTrialStreamIndicator } from '../../server/qqService.mjs';
import { resolveNeteaseStream } from '../../server/neteaseService.mjs';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('Audit Batch 1: Audio identity veto, QQ/NetEase trial & short-circuit, in-flight race & proxy cache', () => {
  test('scoreTrackCandidate hard-vetoes different artists even with identical title and duration', () => {
    const wrongArtist = {
      title: '晴天',
      artist: '某翻唱歌手',
      album: '热门翻唱合集',
      durationSec: 269,
    };
    const scoreWrong = scoreTrackCandidate(wrongArtist, '晴天', '周杰伦', '叶惠美', 269);
    assert.ok(scoreWrong < 0, `different artist must be hard-vetoed (<0), got ${scoreWrong}`);

    const missingRefArtist = {
      title: '晴天',
      artist: '某翻唱歌手',
      album: '无关专辑',
      durationSec: 269,
    };
    const scoreNoRefArtist = scoreTrackCandidate(missingRefArtist, '晴天', '', '', 269);
    assert.ok(scoreNoRefArtist < 120, `missing reference artist without album match must stay <120, got ${scoreNoRefArtist}`);

    // Genuine same recording (even Traditional/Simplified) still scores strongly above 120
    const rightRecording = {
      title: '晴天',
      artist: '周杰倫',
      album: '葉惠美',
      durationSec: 269,
    };
    const scoreRight = scoreTrackCandidate(rightRecording, '晴天', '周杰伦', '叶惠美', 269);
    assert.ok(scoreRight >= 300, `same recording should pass with high score, got ${scoreRight}`);

    // Live vs Studio edition conflict still hard-vetoed
    const liveMismatch = {
      title: '晴天 (Live)',
      artist: '周杰伦',
      album: '演唱会现场',
      durationSec: 269,
    };
    assert.ok(scoreTrackCandidate(liveMismatch, '晴天', '周杰伦', '叶惠美', 269) < 0);
  });

  test('resolveCachedStream emits zero unhandledRejection on failure and stale in-flight never overwrites forceRefresh', async () => {
    const unhandled = [];
    const onUnhandled = (reason) => unhandled.push(reason);
    process.on('unhandledRejection', onUnhandled);
    try {
      await assert.rejects(
        () =>
          resolveCachedStream('qq', 'reject-test-1', '', false, {}, async () => {
            throw new Error('simulated upstream reject');
          }),
        /simulated upstream reject/
      );
      await new Promise((r) => setTimeout(r, 20));
      assert.equal(unhandled.length, 0, 'in-flight cleanup must not create a floating unhandledRejection');

      // Same-key stale request completes AFTER forceRefresh -> cache MUST keep NEW, not OLD
      let releaseOld;
      const oldPending = resolveCachedStream(
        'qq',
        'race-key-1',
        '',
        false,
        {},
        () =>
          new Promise((resolve) => {
            releaseOld = () => resolve({ url: 'https://cdn.example/OLD.flac', ext: 'flac' });
          })
      );
      const fresh = await resolveCachedStream('qq', 'race-key-1', '', true, {}, async () => ({
        url: 'https://cdn.example/NEW.flac',
        ext: 'flac',
      }));
      assert.equal(fresh.url, 'https://cdn.example/NEW.flac');

      releaseOld();
      const oldResult = await oldPending;
      assert.equal(oldResult.url, 'https://cdn.example/OLD.flac');

      const third = await resolveCachedStream('qq', 'race-key-1', '', false, {}, async () => ({
        url: 'https://cdn.example/UNEXPECTED.flac',
        ext: 'flac',
      }));
      assert.equal(third.url, 'https://cdn.example/NEW.flac', 'late OLD result must never overwrite newer forceRefresh');
    } finally {
      process.off('unhandledRejection', onUnhandled);
    }
  });

  test('isQqTrialStreamIndicator flags RS02 / O400 / is_try / unauthenticated C400 probe as trial', () => {
    assert.equal(isQqTrialStreamIndicator('RS02003OUlho2HcRHC.mp3?vkey=1', 'RS02003OUlho2HcRHC.mp3'), true);
    assert.equal(isQqTrialStreamIndicator('C400001abc.m4a?is_try=1', 'C400001abc.m4a'), true);
    assert.equal(isQqTrialStreamIndicator('C400001abc.m4a?vkey=1', 'C400001abc.m4a', { is_try: 1 }), true);
    assert.equal(
      isQqTrialStreamIndicator('C400001abc.m4a?vkey=1', 'C400001abc.m4a', null, { fallbackProbeWithoutCookie: true }),
      true
    );
    assert.equal(isQqTrialStreamIndicator('F000003OUlho2HcRHC.flac?vkey=1', 'F000003OUlho2HcRHC.flac'), false);
  });

  test('resolveNeteaseStream short-circuits on authoritative code -110 instead of running 8 serial requests', async () => {
    let calls = 0;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => {
      calls += 1;
      return new Response(
        JSON.stringify({ code: 200, data: [{ id: 123456, url: null, code: -110, fee: 1 }] }),
        { status: 200, headers: { 'Content-Type': 'application/json' } }
      );
    });

    await assert.rejects(() => resolveNeteaseStream('123456', 'hires', ''), /黑胶 VIP|版权限制/);
    assert.equal(calls, 1, 'explicit code -110 must short-circuit after 1 request instead of 8');
  });

  test('/api/stream/audio sets Cache-Control: no-store and does not fabricate Accept-Ranges on plain 200', async () => {
    const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'glow-audio-proxy-test-'));
    const srv = await startBridgeServer({
      port: 0,
      host: '127.0.0.1',
      dataDir: path.join(tmpRoot, 'data'),
      disableSmtcWorker: true,
    });
    const port = srv.port;

    try {
      vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => {
        const u = String(url);
        if (u.includes('musicu.fcg')) {
          return new Response(
            JSON.stringify({
              req_0: {
                code: 0,
                data: {
                  sip: ['https://audio-upstream.test/'],
                  midurlinfo: [{ filename: 'M800003testmid99.mp3', purl: 'M800003testmid99.mp3?vkey=ok' }],
                },
              },
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } }
          );
        }
        if (u.includes('audio-upstream.test')) {
          // Upstream ignores Range and returns 200 WITHOUT Accept-Ranges header
          return new Response(new Uint8Array([1, 2, 3, 4]), {
            status: 200,
            headers: { 'Content-Type': 'audio/mpeg', 'Content-Length': '4' },
          });
        }
        return new Response('not found', { status: 404 });
      });

      const resp = await new Promise((resolve, reject) => {
        const req = http.request(
          { host: '127.0.0.1', port, path: '/api/stream/audio.mp3?backend=qq&id=003testmid99', method: 'GET' },
          (res) => {
            const chunks = [];
            res.on('data', (c) => chunks.push(c));
            res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
          }
        );
        req.on('error', reject);
        req.end();
      });

      assert.equal(resp.status, 200);
      assert.equal(resp.headers['cache-control'], 'no-store');
      assert.equal(resp.headers['accept-ranges'], undefined, 'must not fabricate Accept-Ranges when upstream omitted it');
      assert.equal(resp.body.length, 4);
    } finally {
      await srv.close();
      fs.rmSync(tmpRoot, { recursive: true, force: true });
    }
  });
});
