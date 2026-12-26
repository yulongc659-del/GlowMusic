import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { vi } from 'vitest';
import { App } from '../../src/App';
import type { CatalogSearchResult, CatalogTrack } from '../../src/core/musicPlatformApi';
import type { LyricTrack } from '../../src/core/lyrics/types';

const calls = vi.hoisted(() => ({ stream: vi.fn(), lyrics: vi.fn(), recent: vi.fn(), search: vi.fn() }));
interface ShellProps {
  displayedTrack: LyricTrack;
  repeatMode: string;
  searchQuery: string;
  searchResult: CatalogSearchResult | null;
  searching: boolean;
  onSearchSubmit(query: string): void;
  onPlayCatalogTrack(track: CatalogTrack, queue?: CatalogTrack[]): void;
  onCycleRepeat(): void;
}
let shell: ShellProps;
let ended: () => void;
vi.mock('../../src/components/PlayerShell', () => ({
  PlayerShell: (props: ShellProps) => { shell = props; return null; },
}));
vi.mock('../../src/components/PhoneStage', () => ({
  PhoneStage: (props: { onTrackEnded(): void }) => { ended = props.onTrackEnded; return null; },
}));
vi.mock('../../src/core/musicPlatformApi', async (load) => {
  const original = await load<typeof import('../../src/core/musicPlatformApi')>();
  return {
    ...original,
    resolveTrackStream: calls.stream,
    recordRecentTrackApi: calls.recent,
    searchCatalog: calls.search,
    fetchAccountStatus: async () => ({
      settings: { ...original.DEFAULT_APP_SETTINGS, activeBackend: 'qq' },
      accounts: { netease: { loggedIn: false }, qq: { loggedIn: false } },
    }),
    fetchCatalogHome: async () => ({ shelves: [] }),
    fetchLibraryState: async () => ({ ok: true, favorites: [], recent: [] }),
    fetchPlatformLibraries: async () => ({ ok: true, platforms: {} }),
    refreshPlatformLibraries: async () => ({ ok: true, platforms: {} }),
  };
});
vi.mock('../../src/core/liveSync', async (load) => ({
  ...(await load<typeof import('../../src/core/liveSync')>()),
  fetchAutoLyrics: calls.lyrics,
}));

export const track = (name: string): CatalogTrack => ({
  id: 'qq:' + name, rawId: name, backend: 'qq', title: name,
  album: 'Fixture', artist: 'Fixture', durationSec: 30, artworkUrl: '',
});
export const stream = (name: string) => ({ ok: true, audioUrl: 'blob:fixture-' + name });
export const lyric = (name: string) => ({ found: true, content: '[00:02]' + name, format: 'lrc' });

export async function withApp<T>(run: (app: { shell: () => ShellProps; ended: () => void }) => Promise<T>) {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
  vi.useFakeTimers();
  vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null);
  calls.stream.mockReset().mockImplementation(async (_, name) => stream(name));
  calls.search.mockReset();
  calls.recent.mockReset().mockResolvedValue({ ok: true, recent: [] });
  calls.lyrics.mockReset().mockImplementation(async ({ title }) => lyric(title));
  window.history.replaceState({}, '', '/?mode=phone');
  const container = document.createElement('div');
  document.body.appendChild(container);
  const root = createRoot(container);
  try {
    await act(async () => root.render(<App />));
    return await run({ shell: () => shell, ended: () => ended() });
  } finally {
    await act(async () => root.unmount());
    container.remove();
    window.localStorage.clear();
    vi.clearAllTimers();
    vi.useRealTimers();
  }
}

export { calls };
