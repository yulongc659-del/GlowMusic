// @vitest-environment jsdom
import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, describe, test, vi } from 'vitest';
import { ManualGlowModal } from '../../src/components/ManualGlowModal';
import { QueueDrawer } from '../../src/components/QueueDrawer';
import { TuningPage } from '../../src/components/TuningPage';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import type { LiveSyncStatus } from '../../src/core/liveSync';
import type { CatalogTrack } from '../../src/core/musicPlatformApi';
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

const SAMPLE_DISPLAY_TRACK: LyricTrack = {
  id: 'ne:1',
  title: '晴天',
  artist: '周杰伦',
  album: '叶惠美',
  coverDataUrl: 'data:image/png;base64,iVBORw0KGgo=',
  duration: 269,
  accentColor: '#fa2d48',
  badge: 'TTML',
  lines: [],
};

describe('Audit Batch 4: Keyboard a11y, focus trap, queueEntryId, WebGL recovery & TuningPage modal trigger', () => {
  test('ManualGlowModal captures trigger focus, auto-focuses search input, traps Tab, and restores focus on close', async () => {
    const triggerBtn = document.createElement('button');
    triggerBtn.textContent = 'Trigger';
    document.body.appendChild(triggerBtn);
    triggerBtn.focus();
    assert.equal(document.activeElement, triggerBtn);

    activeContainer = document.createElement('div');
    document.body.appendChild(activeContainer);
    activeRoot = createRoot(activeContainer);

    const lines = new Map([
      ['text:故事的小黄花', { lineKey: 'text:故事的小黄花', text: '故事的小黄花', occurrences: [] }],
    ]);
    const onClose = vi.fn();

    const renderModal = (open: boolean) => {
      act(() => {
        activeRoot!.render(
          <ManualGlowModal
            open={open}
            trackTitle="晴天"
            trackKey="track:ne:1"
            lines={lines}
            marks={[]}
            allMarksByTrack={{}}
            onMark={vi.fn()}
            onImportMarks={vi.fn(() => 0)}
            onClose={onClose}
          />
        );
      });
    };

    renderModal(true);
    // Flush requestAnimationFrame initial focus
    await act(async () => {
      await new Promise((r) => setTimeout(r, 30));
    });
    const searchInput = activeContainer.querySelector<HTMLInputElement>('.mg-search-input');
    assert.ok(searchInput);
    assert.equal(document.activeElement, searchInput, 'modal must focus search input on open');

    // Shift+Tab from first focusable cycles inside modal
    const closeBtn = activeContainer.querySelector<HTMLButtonElement>('.mg-modal-close-btn');
    assert.ok(closeBtn);
    closeBtn.focus();
    act(() => {
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true }));
    });
    assert.ok(
      activeContainer.querySelector('.mg-modal-sheet')?.contains(document.activeElement),
      'Shift+Tab must remain trapped inside modal'
    );

    // Close modal -> restores focus back to triggerBtn!
    renderModal(false);
    assert.equal(document.activeElement, triggerBtn, 'closing modal must restore focus to triggering element');
    triggerBtn.remove();
  });

  test('QueueDrawer handles duplicate tracks via unique queueEntryId for active slot and deletion', () => {
    activeContainer = document.createElement('div');
    document.body.appendChild(activeContainer);
    activeRoot = createRoot(activeContainer);

    const dupTrackA: CatalogTrack = {
      id: 'ne:100',
      queueEntryId: 'qe-1-ne:100',
      rawId: '100',
      backend: 'netease',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      durationSec: 269,
      artworkUrl: '',
    };
    const trackB: CatalogTrack = {
      id: 'ne:200',
      queueEntryId: 'qe-2-ne:200',
      rawId: '200',
      backend: 'netease',
      title: '七里香',
      artist: '周杰伦',
      album: '七里香',
      durationSec: 299,
      artworkUrl: '',
    };
    const dupTrackC: CatalogTrack = {
      ...dupTrackA,
      queueEntryId: 'qe-3-ne:100',
    };

    const onRemove = vi.fn();
    act(() => {
      activeRoot!.render(
        <QueueDrawer
          open={true}
          displayedTrack={SAMPLE_DISPLAY_TRACK}
          isPlaying={true}
          liveStatus={BASE_LIVE_STATUS}
          queue={[dupTrackA, trackB, dupTrackC]}
          activeCatalogId="ne:100"
          activeQueueEntryId="qe-3-ne:100"
          recentTracks={[]}
          shuffleEnabled={false}
          repeatMode="off"
          onClose={vi.fn()}
          onToggleShuffle={vi.fn()}
          onCycleRepeat={vi.fn()}
          onPlayQueueTrack={vi.fn()}
          onRemoveQueueTrack={onRemove}
          onClearQueue={vi.fn()}
          onPlayLibraryItem={vi.fn()}
        />
      );
    });

    // When active is qe-3 (index 2), upNext wraps around to [qe-1 (晴天), qe-2 (七里香)]
    const rows = activeContainer.querySelectorAll('.queue-item-row');
    assert.equal(rows.length, 2);
    assert.ok(rows[0].textContent?.includes('晴天'));
    assert.ok(rows[1].textContent?.includes('七里香'));

    // Removing the first upNext item passes its unique queueEntryId (qe-1-ne:100), not shared ne:100!
    const delBtn = rows[0].querySelector('.queue-item-del') as HTMLButtonElement;
    act(() => {
      delBtn.click();
    });
    assert.deepEqual(onRemove.mock.calls[0], ['qe-1-ne:100']);
  });

  test('TuningPage renders visual ManualGlowModal launcher button and invokes callback', () => {
    activeContainer = document.createElement('div');
    document.body.appendChild(activeContainer);
    activeRoot = createRoot(activeContainer);
    const onOpenModal = vi.fn();

    act(() => {
      activeRoot!.render(
        <TuningPage
          config={DEFAULT_ENGINE_CONFIG}
          showTranslation={true}
          liveStatus={BASE_LIVE_STATUS}
          tracks={[]}
          activeTrackId=""
          manualGlowTrackKey="track:ne:1"
          manualGlowLines={new Map()}
          manualGlowMarks={[]}
          dropHint={null}
          diagnosticSlot={null}
          onChangeConfig={vi.fn()}
          onResetConfig={vi.fn()}
          onToggleShowTranslation={vi.fn()}
          onChangeLyricOffset={vi.fn()}
          onToggleLiveSync={vi.fn()}
          onRefetchLiveLyrics={vi.fn()}
          onSelectTrack={vi.fn()}
          onDropFiles={vi.fn()}
          onManualGlowMark={vi.fn()}
          onOpenManualGlowModal={onOpenModal}
          onOpenLyricsPreview={vi.fn()}
          onOpenSettings={vi.fn()}
        />
      );
    });

    const openBtn = Array.from(activeContainer.querySelectorAll('button')).find((b) =>
      b.textContent?.includes('打开逐行标记弹窗')
    );
    assert.ok(openBtn, 'TuningPage must provide button to launch visual ManualGlowModal');
    act(() => {
      openBtn!.click();
    });
    assert.equal(onOpenModal.mock.calls.length, 1);
  });

  test('PhoneStage hooks webglcontextlost/restored, PlayerShell supports compact auto-collapse & sidebar Settings, and App supports desktop shortcuts', () => {
    const root = path.resolve(process.cwd());
    const stageSrc = fs.readFileSync(path.join(root, 'src/components/PhoneStage.tsx'), 'utf8');
    const shellSrc = fs.readFileSync(path.join(root, 'src/components/PlayerShell.tsx'), 'utf8');
    const appSrc = fs.readFileSync(path.join(root, 'src/App.tsx'), 'utf8');

    assert.ok(stageSrc.includes('webglcontextlost') && stageSrc.includes('webglcontextrestored'));
    assert.ok(shellSrc.includes('window.innerWidth <= 960') && shellSrc.includes('pl-sidebar-settings-btn'));
    assert.ok(appSrc.includes("e.key.toLowerCase() === 'k'") && appSrc.includes('seekBy(-5)') && appSrc.includes("lower === 'm'"));
  });
});
