// @vitest-environment jsdom
import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, describe, test, vi } from 'vitest';
import { GlassControls } from '../../src/components/GlassControls';
import { buildStarredFavoritesList } from '../../src/components/CatalogBrowser';
import { updateAppSettings } from '../../src/core/musicPlatformApi';
import type { LiveSyncStatus } from '../../src/core/liveSync';
import type { LyricTrack } from '../../src/core/lyrics/types';

(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

let activeContainer: HTMLDivElement | null = null;
let activeRoot: ReturnType<typeof createRoot> | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot?.unmount();
    });
    activeRoot = null;
  }
  if (activeContainer) {
    activeContainer.remove();
    activeContainer = null;
  }
  vi.restoreAllMocks();
});

const SAMPLE_TRACK: LyricTrack = {
  id: 'ne:186016',
  title: '这是一首超级超级超级长的测试歌曲名称用来验证不会与右侧星标按钮重叠超过边界',
  artist: '周杰伦',
  album: '叶惠美',
  coverDataUrl: 'data:image/png;base64,iVBORw0KGgo=',
  duration: 269,
  accentColor: '#fa2d48',
  badge: 'TTML',
  lines: [],
};

const BASE_LIVE_STATUS: LiveSyncStatus = {
  enabled: false,
  bridgeOnline: true,
  hasSession: false,
  isAppleMusic: false,
  appLabel: '站内直连',
  lyricStatus: 'matched',
  lyricSource: 'TTML',
  lyricSourcePref: 'auto',
  matchedLyricSource: 'ttml',
  syllableSynced: true,
  lyricOffsetSec: 0,
};

function renderGlass(overrides: Partial<React.ComponentProps<typeof GlassControls>> = {}) {
  activeContainer = document.createElement('div');
  document.body.appendChild(activeContainer);
  activeRoot = createRoot(activeContainer);
  const props: React.ComponentProps<typeof GlassControls> = {
    track: SAMPLE_TRACK,
    duration: 269,
    isPlaying: false,
    controlsDimmed: false,
    synthEnabled: false,
    bgScrimStrength: 0.35,
    bgSaturation: 1.5,
    bgDepthContrast: 1.04,
    stageMode: 'dual',
    showTranslation: true,
    showLyricsLayer: true,
    liveStatus: BASE_LIVE_STATUS,
    streamQualityLabel: '网易云 标准 128k',
    volume: 0.4,
    muted: false,
    isFavorited: false,
    shuffleEnabled: false,
    repeatMode: 'off',
    queueCount: 1,
    queueOpen: false,
    onTogglePlay: vi.fn(),
    onSeek: vi.fn(),
    onPrevTrack: vi.fn(),
    onNextTrack: vi.fn(),
    onToggleSynth: vi.fn(),
    onChangeVolume: vi.fn(),
    onToggleMute: vi.fn(),
    onToggleFavorite: vi.fn(),
    onToggleShuffle: vi.fn(),
    onCycleRepeat: vi.fn(),
    onToggleQueue: vi.fn(),
    onToggleTranslation: vi.fn(),
    onToggleLiveSync: vi.fn(),
    onChangeLyricOffset: vi.fn(),
    onChangeLyricSourcePref: vi.fn(),
    onSetGlobalLyricSourcePref: vi.fn(),
    globalLyricSourcePref: 'auto',
    onChangeConfig: vi.fn(),
    onRefetchLiveLyrics: vi.fn(),
    onUserActivity: vi.fn(),
    ...overrides,
  };
  act(() => {
    activeRoot!.render(<GlassControls {...props} />);
  });
  return { container: activeContainer, props };
}

describe('Audit Batch 3: UI state honesty, favorites aggregation, quality badges, safe volume & hotzones', () => {
  test('updateAppSettings rejects on HTTP 500 JSON instead of returning fake success', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
      new Response(JSON.stringify({ ok: false, error: 'Disk full' }), {
        status: 500,
        headers: { 'Content-Type': 'application/json' },
      })
    );
    await assert.rejects(() => updateAppSettings({ lyricSourcePref: 'qq' }), /Disk full/);
  });

  test('buildStarredFavoritesList aggregates local starred + platform liked tracks and excludes library-only items', () => {
    const res = buildStarredFavoritesList({
      favorites: [
        {
          key: 'netease:ne:1',
          id: 'ne:1',
          rawId: '1',
          backend: 'netease',
          title: '仅加入资料库未标星',
          artist: '歌手A',
          album: '专辑A',
          durationSec: 200,
          artworkUrl: '',
        },
        {
          key: 'itunes:999',
          id: '999',
          rawId: '999',
          backend: 'itunes',
          title: '本机标星曲',
          artist: '歌手B',
          album: '专辑B',
          durationSec: 210,
          artworkUrl: '',
        },
      ],
      recentTracks: [],
      starredKeys: ['itunes:999'],
      platformLibraries: {
        netease: {
          platform: 'netease',
          snapshot: {
            platform: 'netease',
            likedTracks: [
              {
                id: 'ne:42',
                rawId: '42',
                backend: 'netease',
                title: '网易云红心曲',
                artist: '歌手C',
                album: '专辑C',
                durationSec: 220,
                artworkUrl: '',
              },
            ],
            likedSongKeys: ['netease:song_id:42'],
            playlists: [],
            coverage: 'complete',
            totalLikedCount: 1,
            syncedAt: Date.now(),
          },
          lastSyncAt: Date.now(),
          syncing: false,
          error: '',
        },
      },
    });

    assert.equal(res.bySource.local.length, 1);
    assert.equal(res.bySource.local[0].title, '本机标星曲');
    assert.equal(res.bySource.netease.length, 1);
    assert.equal(res.bySource.netease[0].title, '网易云红心曲');
    assert.equal(res.all.length, 2);
    assert.equal(
      res.all.some((t) => t.title === '仅加入资料库未标星'),
      false,
      'unstarred + library-only track must stay in 最近添加, not 喜爱歌曲'
    );
  });

  test('GlassControls shows honest quality/trial badges, steps volume +10% (not 100%), and shows lyric recovery pills', () => {
    const onChangeVolume = vi.fn();
    const onRefetchLiveLyrics = vi.fn();
    const onChangeLyricSourcePref = vi.fn();

    // 1) Standard 128k: no LosslessIcon SVG, safe +10% volume step
    const { container } = renderGlass({
      streamQualityLabel: '网易云 标准 128k',
      volume: 0.4,
      onChangeVolume,
      onRefetchLiveLyrics,
      onChangeLyricSourcePref,
      liveStatus: { ...BASE_LIVE_STATUS, lyricStatus: 'error' },
    });

    const badge = container.querySelector('.am-lossless-badge');
    assert.ok(badge, 'quality badge should render for active track');
    assert.equal(badge?.querySelector('svg'), null, '128k stream must NOT show lossless waveform icon');
    assert.equal(badge?.classList.contains('is-trial'), false);

    // Click right speaker button -> +10% (0.5), NOT 1.0!
    const volUpBtn = container.querySelector('button[aria-label="增大音量"]') as HTMLButtonElement;
    assert.ok(volUpBtn);
    act(() => {
      volUpBtn.click();
    });
    assert.deepEqual(onChangeVolume.mock.calls[0], [0.5]);

    // Lyric recovery pills visible on lyricStatus === 'error'
    const recoveryBar = container.querySelector('.dual-lyric-recovery-bar');
    assert.ok(recoveryBar, 'recovery bar should render on lyric error');
    const retryBtn = recoveryBar?.querySelector('.dual-lyric-recovery-pill.primary') as HTMLButtonElement;
    act(() => {
      retryBtn.click();
    });
    assert.equal(onRefetchLiveLyrics.mock.calls.length, 1);

    const qqBtn = Array.from(recoveryBar?.querySelectorAll('button') || []).find((b) =>
      b.textContent?.includes('QQ 词源')
    ) as HTMLButtonElement;
    act(() => {
      qqBtn.click();
    });
    assert.deepEqual(onChangeLyricSourcePref.mock.calls[0], ['qq']);

    // 2) Trial stream shows warm amber .is-trial pill; idle empty hides badge
    act(() => {
      activeRoot!.unmount();
    });
    activeContainer?.remove();
    const trialView = renderGlass({ streamQualityLabel: 'QQ 标准 · 试听' });
    const trialBadge = trialView.container.querySelector('.am-lossless-badge');
    assert.equal(trialBadge?.classList.contains('is-trial'), true);

    act(() => {
      activeRoot!.unmount();
    });
    activeContainer?.remove();
    const idleView = renderGlass({
      track: { ...SAMPLE_TRACK, id: 'idle-empty', title: '暂未播放曲目' },
      streamQualityLabel: '',
    });
    assert.equal(idleView.container.querySelector('.am-lossless-badge'), null, 'idle state must hide lossless badge');
  });

  test('Static CSS, shader brightGuard & copy checks prevent regression of Win11 grabber, title overlap & stale hints', () => {
    const root = path.resolve(process.cwd());
    const appSrc = fs.readFileSync(path.join(root, 'src/App.tsx'), 'utf8');
    const settingsSrc = fs.readFileSync(path.join(root, 'src/components/SettingsView.tsx'), 'utf8');
    const cssSrc = fs.readFileSync(path.join(root, 'src/styles/studio.css'), 'utf8');
    const fragSrc = fs.readFileSync(path.join(root, 'src/renderer/shaders/fluidComposite.frag.glsl'), 'utf8');

    assert.equal(appSrc.includes('右下角'), false, 'stale 右下角 hint must be gone from App.tsx');
    assert.equal(settingsSrc.includes('右下角'), false, 'stale 右下角 hint must be gone from SettingsView.tsx');
    assert.ok(cssSrc.includes('z-index: 95;'), '.dual-grabber-zone must sit above .electron-drag-bar (z-index 90)');
    assert.ok(fragSrc.includes('smoothstep(0.32, 0.78, l3)'), 'brightGuard must protect pure-white covers');
  });
});
