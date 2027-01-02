import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  artistAliasTokens,
  classifyArtistReleases,
  cleanEditorialText,
  formatChineseDate,
  formatChineseDateFromMillis,
  isReliableArtistNameMatch,
  normalizeMatchToken,
} from '../../server/catalogProfileHelpers.mjs';
import { fetchUnifiedArtistProfile } from '../../server/catalogProfileService.mjs';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('catalogProfileHelpers (1:1 iOS AppleCatalogService parity)', () => {
  it('normalizes mixed CJK/ASCII tokens cleanly', () => {
    expect(normalizeMatchToken('  周杰伦 (Jay Chou)  ')).toBe('周杰伦jaychou');
    expect(normalizeMatchToken('叶惠美 - 专辑')).toBe('叶惠美专辑');
  });

  it('cleans HTML and entity-encoded editorial notes', () => {
    expect(
      cleanEditorialText('  <p>第一段<br/>第二行 &amp; &quot;晴天&quot;</p>\n\n\n\n尾注&nbsp;  ')
    ).toBe('第一段\n第二行 & "晴天"\n\n尾注');
  });

  it('formats ISO and millisecond timestamps into Chinese dates in UTC+8', () => {
    expect(formatChineseDate('2003-07-31T00:00:00Z')).toBe('2003年7月31日');
    expect(formatChineseDate('invalid')).toBeNull();
    // 2003-07-31 00:00:00 UTC+8 == 2003-07-30T16:00:00Z
    const ms = Date.UTC(2003, 6, 30, 16, 0, 0);
    expect(formatChineseDateFromMillis(ms)).toEqual({
      date: '2003年7月31日',
      year: '2003',
    });
  });

  it('classifies releases chronologically into latestRelease, essentialAlbums, albums, and singlesAndEPs', () => {
    const releases = [
      { id: '1', title: '叶惠美', releaseDate: '2003年7月31日', releaseYear: '2003', trackCount: 11 },
      { id: '2', title: '范特西', releaseDate: '2001年9月14日', releaseYear: '2001', trackCount: 10 },
      { id: '3', title: '太阳之子 - Single', releaseDate: '2026年3月25日', releaseYear: '2026', trackCount: 1 },
      { id: '4', title: '最伟大的作品', releaseDate: '2022年7月15日', releaseYear: '2022', trackCount: 12 },
      { id: '5', title: '七里香', releaseDate: '2004年8月3日', releaseYear: '2004', trackCount: 10 },
      { id: '6', title: '叶惠美', releaseDate: '2003年7月31日', releaseYear: '2003', trackCount: 11 }, // duplicate
      { id: '7', title: '圣诞星', releaseDate: '2023年12月22日', releaseYear: '2023', trackCount: 1 },
    ];

    const res = classifyArtistReleases(releases);
    expect(res.latestRelease?.title).toBe('太阳之子 - Single');
    expect(res.albums.map((a) => a.title)).toEqual(['最伟大的作品', '七里香', '叶惠美', '范特西']);
    expect(res.essentialAlbums).toHaveLength(3);
    expect(res.singlesAndEPs.map((s) => s.title)).toEqual(['太阳之子 - Single', '圣诞星']);
  });

  it('matches cross-platform artist aliases safely without partial-substring false positives', () => {
    expect(artistAliasTokens('G.E.M. 邓紫棋').has('邓紫棋')).toBe(true);
    expect(isReliableArtistNameMatch('邓紫棋', 'G.E.M. 邓紫棋')).toBe(true);
    expect(isReliableArtistNameMatch('周杰倫', '周杰伦')).toBe(true);
    expect(isReliableArtistNameMatch('Jay Chou', '周杰伦 (Jay Chou)')).toBe(true);
    expect(isReliableArtistNameMatch('周', '周杰伦')).toBe(false);
    expect(isReliableArtistNameMatch('陈', '陈奕迅')).toBe(false);
  });

  it('fetchUnifiedArtistProfile unifies netease/kugou/itunes to QQ-first and falls back to native for QQ-missing indie artists', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (url, init) => {
      const u = String(url);
      // 1) QQ smartbox lookup
      if (u.includes('smartbox_new.fcg')) {
        const key = decodeURIComponent(new URL(u).searchParams.get('key') || '');
        if (key.includes('邓紫棋')) {
          return new Response(
            JSON.stringify({
              code: 0,
              data: {
                singer: {
                  itemlist: [{ mid: '001fNHEf1SFEFN', name: 'G.E.M. 邓紫棋', pic: '' }],
                },
              },
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } }
          );
        }
        return new Response(JSON.stringify({ code: 0, data: { singer: { itemlist: [] } } }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }

      // 2) QQ musicu artist profile + search
      if (u.includes('musicu.fcg')) {
        const body = String(init?.body || '');
        if (body.includes('GetSingerSongList') && body.includes('001fNHEf1SFEFN')) {
          return new Response(
            JSON.stringify({
              songs: {
                code: 0,
                data: {
                  songList: [
                    {
                      songInfo: {
                        mid: '001song1',
                        id: 1001,
                        name: '泡沫',
                        singer: [{ mid: '001fNHEf1SFEFN', name: 'G.E.M. 邓紫棋' }],
                        album: { mid: '001alb1', name: 'Xposed' },
                        interval: 258,
                      },
                    },
                  ],
                },
              },
              albums: {
                code: 0,
                data: {
                  albumList: [
                    {
                      albumMid: '001alb1',
                      albumName: '启示录',
                      publishDate: '2022-09-23',
                      totalNum: 14,
                    },
                  ],
                },
              },
              detail: {
                code: 0,
                data: {
                  singer_list: [
                    {
                      basic_info: { name: 'G.E.M. 邓紫棋', singer_pmid: '001fNHEf1SFEFN' },
                      ex_info: { desc: 'QQ 完整歌手档案', birth_place: '中国上海', birthday: '1991-08-16', genre: 'Pop' },
                      pic: { pic: 'https://y.gtimg.cn/music/photo_new/T001R800x800M000001fNHEf1SFEFN.jpg' },
                    },
                  ],
                },
              },
            }),
            { status: 200, headers: { 'Content-Type': 'application/json' } }
          );
        }
        return new Response(JSON.stringify({ code: 0, data: {} }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }

      // 3) QQ legacy search (empty for indie artist)
      if (u.includes('y.qq.com')) {
        return new Response(JSON.stringify({ code: 0, data: { song: { list: [] } } }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }

      // 4) NetEase native indie artist fallback
      if (u.includes('music.163.com/api/v1/artist/987654')) {
        return new Response(
          JSON.stringify({
            code: 200,
            artist: { id: 987654, name: '网易云独立乐队', picUrl: 'https://p1.music.126.net/indie.jpg' },
            hotSongs: [
              {
                id: 55501,
                name: '午夜信号',
                ar: [{ id: 987654, name: '网易云独立乐队' }],
                al: { id: 77701, name: '独立专辑', picUrl: 'https://p1.music.126.net/alb.jpg' },
                dt: 215000,
              },
            ],
          }),
          { status: 200, headers: { 'Content-Type': 'application/json' } }
        );
      }
      if (u.includes('music.163.com/api/artist/albums/987654')) {
        return new Response(JSON.stringify({ code: 200, hotAlbums: [] }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      if (u.includes('music.163.com/api/artist/desc?id=987654')) {
        return new Response(JSON.stringify({ code: 200, briefDesc: '独立音乐人简介' }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }

      // 5) iTunes genre enrichment fallback
      if (u.includes('itunes.apple.com')) {
        return new Response(JSON.stringify({ results: [] }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }

      return new Response('{}', { status: 404 });
    });

    const fromNetease = await fetchUnifiedArtistProfile({ backend: 'netease', id: '7763', name: '邓紫棋' });
    const fromKugou = await fetchUnifiedArtistProfile({ backend: 'kugou', id: '3520', name: 'G.E.M.邓紫棋' });
    const fromApple = await fetchUnifiedArtistProfile({ backend: 'itunes', id: '300117', name: '鄧紫棋' });

    for (const p of [fromNetease, fromKugou, fromApple]) {
      expect(p.backend).toBe('qq');
      expect(p.id).toBe('001fNHEf1SFEFN');
      expect(p.name).toBe('G.E.M. 邓紫棋');
      expect(p.originPlace).toBe('中国上海');
      expect(p.biography).toBe('QQ 完整歌手档案');
    }

    // Indie artist absent on QQ cleanly falls back to native NetEase
    const indie = await fetchUnifiedArtistProfile({ backend: 'netease', id: '987654', name: '网易云独立乐队' });
    expect(indie.backend).toBe('netease');
    expect(indie.id).toBe('987654');
    expect(indie.name).toBe('网易云独立乐队');
    expect(indie.topSongs).toHaveLength(1);
  });
});
