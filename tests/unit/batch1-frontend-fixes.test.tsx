// @vitest-environment jsdom
import React, { act } from 'react';
import { createRoot } from 'react-dom/client';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ErrorBoundary } from '../../src/components/ErrorBoundary';
import {
  clearProfileCaches,
  fetchAlbumProfile,
  fetchArtistProfile,
} from '../../src/core/musicPlatformApi';

describe('Batch 1 Audit Fixes — Profile API Strict Validation, LRU Cache & ErrorBoundary', () => {
  afterEach(() => {
    clearProfileCaches();
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it('N01 / P0-3: fetchArtistProfile & fetchAlbumProfile reject HTTP 500 errors and never poison cache', async () => {
    let call = 0;
    const mockFetch = vi.fn(async (url: string) => {
      call += 1;
      if (call <= 2) {
        return new Response(JSON.stringify({ ok: false, error: '上游服务异常' }), { status: 500 });
      }
      if (String(url).includes('/api/catalog/artist')) {
        return new Response(
          JSON.stringify({
            id: '6452',
            backend: 'netease',
            name: '周杰伦',
            artworkUrl: '',
            topSongs: [],
            essentialAlbums: [],
            albums: [],
            singlesAndEPs: [],
          }),
          { status: 200 }
        );
      }
      return new Response(
        JSON.stringify({
          id: '18918',
          backend: 'netease',
          title: '叶惠美',
          artist: '周杰伦',
          artworkUrl: '',
          isLossless: true,
          isHiRes: false,
          trackCount: 0,
          tracks: [],
        }),
        { status: 200 }
      );
    });
    vi.stubGlobal('fetch', mockFetch);

    await expect(fetchArtistProfile({ backend: 'netease', id: '6452', name: '周杰伦' })).rejects.toThrow(
      '上游服务异常'
    );
    await expect(fetchAlbumProfile({ backend: 'netease', id: '18918', title: '叶惠美' })).rejects.toThrow(
      '上游服务异常'
    );

    // Retry immediately after failure must hit network (not poisoned cache) and succeed
    const artist = await fetchArtistProfile({ backend: 'netease', id: '6452', name: '周杰伦' });
    expect(artist.name).toBe('周杰伦');
    const album = await fetchAlbumProfile({ backend: 'netease', id: '18918', title: '叶惠美' });
    expect(album.title).toBe('叶惠美');
    expect(mockFetch).toHaveBeenCalledTimes(4);
  });

  it('N08: fetchAlbumProfile deduplicates concurrent in-flight requests and enforces LRU bound', async () => {
    const mockFetch = vi.fn(async (url: string) => {
      const id = new URL(String(url), 'http://127.0.0.1').searchParams.get('id') || '0';
      return new Response(
        JSON.stringify({
          id,
          backend: 'netease',
          title: `Album ${id}`,
          artist: 'Artist',
          artworkUrl: '',
          isLossless: false,
          isHiRes: false,
          trackCount: 0,
          tracks: [],
        }),
        { status: 200 }
      );
    });
    vi.stubGlobal('fetch', mockFetch);

    // 2 concurrent requests for the same album -> only 1 fetch
    const [a1, a2] = await Promise.all([
      fetchAlbumProfile({ backend: 'netease', id: 'same-1' }),
      fetchAlbumProfile({ backend: 'netease', id: 'same-1' }),
    ]);
    expect(a1.title).toBe('Album same-1');
    expect(a2.title).toBe('Album same-1');
    expect(mockFetch).toHaveBeenCalledTimes(1);

    // Fill past 60 LRU cap -> 'same-1' gets evicted and must refetch
    for (let i = 0; i < 65; i += 1) {
      await fetchAlbumProfile({ backend: 'netease', id: `alb-${i}` });
    }
    const callsBeforeRevisit = mockFetch.mock.calls.length;
    await fetchAlbumProfile({ backend: 'netease', id: 'same-1' });
    expect(mockFetch.mock.calls.length).toBe(callsBeforeRevisit + 1);
  });

  it('G01 / G02: ErrorBoundary isolates child render exceptions and recovers on retry', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    let shouldThrow = true;
    const Boom: React.FC = () => {
      if (shouldThrow) throw new Error('Simulated WebGL / Render crash');
      return <div data-testid="recovered">Recovered OK</div>;
    };

    const host = document.createElement('div');
    document.body.appendChild(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(
        <ErrorBoundary title="局部异常" compact>
          <Boom />
        </ErrorBoundary>
      );
    });
    expect(host.textContent).toContain('局部异常');
    expect(host.textContent).toContain('Simulated WebGL / Render crash');

    shouldThrow = false;
    const retryBtn = host.querySelector('button');
    expect(retryBtn).not.toBeNull();
    await act(async () => {
      retryBtn!.click();
    });
    expect(host.querySelector('[data-testid="recovered"]')?.textContent).toBe('Recovered OK');

    await act(async () => {
      root.unmount();
    });
    host.remove();
  });
});
