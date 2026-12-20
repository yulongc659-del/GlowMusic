import { strict as assert } from 'node:assert';
import { test } from 'vitest';
import {
  decodeQqJsonBytes,
  parseQqSearchAlbumsPayload,
  parseQqSearchArtistsPayload,
  parseQqSearchPlaylistsPayload,
  parseQqSearchSongsPayload,
} from '../../server/qqService.mjs';
import { parseQqSearchCandidates } from '../../server/providers/platformProviders.mjs';

test('Issue #4 parses QQ client_search_cp new_json=1 songs and retains album art', () => {
  const payload = {
    code: 0,
    data: {
      song: {
        list: [
          {
            id: 97773,
            mid: '0039MnYb0qxYhV',
            name: '晴天',
            title: '晴天',
            interval: 269,
            singer: [{ id: 4558, mid: '0025NhlN2yWrP4', name: '周杰伦' }],
            album: { id: 8220, mid: '000MkMni19ClKG', name: '叶惠美' },
            file: { media_mid: '003Qui1q2u1Zho', size_flac: 29123456 },
            pay: { pay_play: 1 },
          },
          {
            songid: 102065756,
            songmid: '002Zkt5S2z8egx',
            songname: '七里香',
            interval: 299,
            singer: [{ name: '周杰伦' }],
            albummid: '003DFqvG192p2A',
            albumname: '七里香',
            strMediaMid: '002Zkt5S2z8egx',
          },
        ],
      },
    },
  };

  const songs = parseQqSearchSongsPayload(payload);
  assert.equal(songs.length, 2);
  assert.equal(songs[0].id, 'qq:0039MnYb0qxYhV');
  assert.equal(songs[0].qqSongId, '97773');
  assert.equal(songs[0].mediaMid, '003Qui1q2u1Zho');
  assert.equal(songs[0].album, '叶惠美');
  assert.equal(
    songs[0].artworkUrl,
    'https://y.gtimg.cn/music/photo_new/T002R500x500M000000MkMni19ClKG.jpg'
  );
  assert.deepEqual(songs[0].traits, ['lossless', 'vip']);

  assert.equal(songs[1].id, 'qq:002Zkt5S2z8egx');
  assert.equal(songs[1].title, '七里香');
  assert.equal(songs[1].qqSongId, '102065756');
});

test('Issue #4 parses QQ public artists (t=9 and smartbox), albums (t=8), and playlists', () => {
  const artistT9 = parseQqSearchArtistsPayload({
    data: {
      singer: {
        list: [
          {
            singerMID: '0025NhlN2yWrP4',
            singerName: '<em>周杰伦</em>',
            singerPic: 'http://y.gtimg.cn/music/photo_new/T001R150x150M0000025NhlN2yWrP4.jpg',
          },
        ],
      },
    },
  });
  assert.equal(artistT9.length, 1);
  assert.equal(artistT9[0].id, '0025NhlN2yWrP4');
  assert.equal(artistT9[0].title, '周杰伦');
  assert.ok(artistT9[0].artworkUrl.startsWith('https://'));

  const artistSmartbox = parseQqSearchArtistsPayload({
    data: {
      singer: {
        itemlist: [
          {
            mid: '004Ya5GP1ckXTA',
            name: '晴天姐妹',
            pic: 'http://y.gtimg.cn/music/photo_new/T001R150x150M000004Ya5GP1ckXTA_3.jpg',
          },
        ],
      },
    },
  });
  assert.equal(artistSmartbox.length, 1);
  assert.equal(artistSmartbox[0].id, '004Ya5GP1ckXTA');

  const albums = parseQqSearchAlbumsPayload({
    data: {
      album: {
        list: [
          {
            albumMID: '000MkMni19ClKG',
            albumName: '叶惠美',
            singerName: '周杰伦',
            albumPic: 'http://y.gtimg.cn/music/photo_new/T002R180x180M000000MkMni19ClKG_5.jpg',
          },
        ],
      },
    },
  });
  assert.equal(albums.length, 1);
  assert.equal(albums[0].id, '000MkMni19ClKG');
  assert.equal(albums[0].subtitle, '周杰伦');
  assert.ok(albums[0].artworkUrl.startsWith('https://'));

  const playlists = parseQqSearchPlaylistsPayload({
    data: {
      list: [
        {
          dissid: '7526057833',
          dissname: '<em>晴天</em> &amp; 怀旧金曲',
          imgurl: 'http://music-file.y.qq.com/songlist/cover.jpg',
          creator: { name: '小雨天气' },
        },
      ],
    },
  });
  assert.equal(playlists.length, 1);
  assert.equal(playlists[0].id, '7526057833');
  assert.equal(playlists[0].title, '晴天 & 怀旧金曲');
  assert.equal(playlists[0].subtitle, '小雨天气');
  assert.equal(playlists[0].artworkUrl, 'https://music-file.y.qq.com/songlist/cover.jpg');
});

test('Issue #4 decodes JSONP-wrapped QQ search payloads cleanly', () => {
  const jsonpBytes = new TextEncoder().encode(
    'MusicJsonCallback({"code":0,"data":{"list":[{"dissid":"123","dissname":"测试歌单"}]}})'
  );
  const parsed = decodeQqJsonBytes(jsonpBytes);
  assert.equal(parsed?.code, 0);
  const playlists = parseQqSearchPlaylistsPayload(parsed);
  assert.equal(playlists.length, 1);
  assert.equal(playlists[0].id, '123');
});

test('Issue #4 extracts QQ lyric candidates from both new_json=1 and legacy search payloads', () => {
  const candidates = parseQqSearchCandidates({
    data: {
      song: {
        list: [
          {
            id: 97773,
            mid: '0039MnYb0qxYhV',
            name: '晴天',
            singer: [{ name: '周杰伦' }],
            album: { name: '叶惠美' },
            interval: 269,
          },
          {
            songid: 102065756,
            songmid: '002Zkt5S2z8egx',
            songname: '七里香',
            singer: [{ name: '周杰伦' }],
            albumname: '七里香',
            interval: 299,
          },
        ],
      },
    },
  });
  assert.equal(candidates.length, 2);
  assert.equal(candidates[0].id, '0039MnYb0qxYhV');
  assert.equal(candidates[0].extra?.songId, '97773');
  assert.equal(candidates[0].album, '叶惠美');
  assert.equal(candidates[1].id, '002Zkt5S2z8egx');
  assert.equal(candidates[1].extra?.songId, '102065756');
});
