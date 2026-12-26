import { describe, expect, it } from 'vitest';
import {
  classifyArtistReleases,
  cleanEditorialText,
  formatChineseDate,
  formatChineseDateFromMillis,
  normalizeMatchToken,
} from '../../server/catalogProfileHelpers.mjs';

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
});
