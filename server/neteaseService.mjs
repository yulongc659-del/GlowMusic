import QRCode from 'qrcode';
import {
  classifyArtistReleases,
  cleanEditorialText,
  formatChineseDateFromMillis,
  normalizeMatchToken,
} from './catalogProfileHelpers.mjs';

const NE_REFERER = 'https://music.163.com/';
const NE_BASE_COOKIE = 'os=pc; appver=3.0.18.203152; channel=netease';
const DEFAULT_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const NE_PLACEHOLDER_PIC_ID = '5639395138885805';

function buildCookieHeader(userCookie) {
  const clean = String(userCookie || '').trim();
  return clean ? `${NE_BASE_COOKIE}; ${clean}` : NE_BASE_COOKIE;
}

export function hasMusicUCookie(cookie) {
  return String(cookie || '')
    .split(';')
    .some((seg) => {
      const s = seg.trim();
      return s.startsWith('MUSIC_U=') && s.slice('MUSIC_U='.length).trim().length > 0;
    });
}

/**
 * Normalizes any pasted NetEase cookie format into canonical "MUSIC_U=<val>" (plus optional "; __csrf=<val>").
 */
export function normalizeNeteaseCookie(raw) {
  const trimmed = String(raw || '')
    .trim()
    .replace(/^["'`]+|["'`]+$/g, '')
    .trim();
  if (!trimmed) return '';

  let musicU = '';
  let csrf = '';

  for (const rawLine of trimmed.split(/\r?\n/)) {
    let l = rawLine.trim();
    if (!l) continue;
    const low = l.toLowerCase();
    if (low.startsWith('set-cookie:')) l = l.slice(11).trim();
    else if (low.startsWith('cookie:')) l = l.slice(7).trim();

    if (l.includes('\t')) {
      const cols = l
        .split('\t')
        .map((s) => s.trim())
        .filter(Boolean);
      if (cols.length >= 2) {
        if (cols[0].toLowerCase() === 'music_u' && cols[1]) {
          musicU = cols[1].replace(/^"|"$/g, '');
          continue;
        }
        if (cols[0].toLowerCase() === '__csrf' && cols[1]) {
          csrf = cols[1].replace(/^"|"$/g, '');
          continue;
        }
      }
    }

    const colonIdx = l.indexOf(':');
    if (colonIdx > 0) {
      const kt = l.slice(0, colonIdx).trim().toLowerCase();
      const vt = l
        .slice(colonIdx + 1)
        .trim()
        .split(';')[0]
        .trim()
        .replace(/^"|"$/g, '');
      if (kt === 'music_u' && vt && !vt.includes('=')) {
        musicU = vt;
        continue;
      }
      if (kt === '__csrf' && vt && !vt.includes('=')) {
        csrf = vt;
        continue;
      }
    }

    for (const rawSeg of l.split(';')) {
      let s = rawSeg.trim();
      const slow = s.toLowerCase();
      if (slow.startsWith('set-cookie:')) s = s.slice(11).trim();
      else if (slow.startsWith('cookie:')) s = s.slice(7).trim();
      const eq = s.indexOf('=');
      if (eq > 0) {
        const kt = s.slice(0, eq).trim().toLowerCase();
        const vt = s.slice(eq + 1).trim().replace(/^"|"$/g, '').trim();
        if (kt === 'music_u' && vt) musicU = vt;
        else if (kt === '__csrf' && vt) csrf = vt;
      }
    }
  }

  if (musicU) {
    return csrf ? `MUSIC_U=${musicU}; __csrf=${csrf}` : `MUSIC_U=${musicU}`;
  }

  if (trimmed.length >= 40 && /^[A-Za-z0-9_.\-+~]+$/.test(trimmed)) {
    return `MUSIC_U=${trimmed}`;
  }

  return '';
}

export function stripNeId(raw) {
  return String(raw || '')
    .trim()
    .replace(/^ne-song:|^ne:/i, '');
}

function upgradeCover(url, dim = 480) {
  const u = String(url || '').trim();
  if (!u || u.includes(NE_PLACEHOLDER_PIC_ID)) return '';
  let https = u;
  if (https.startsWith('http://')) https = `https://${https.slice(7)}`;
  else if (https.startsWith('//')) https = `https:${https}`;
  else if (!https.startsWith('https://')) return '';
  return https.includes('?') ? https : `${https}?param=${dim}y${dim}`;
}

function formatPlayCount(n) {
  const num = Number(n) || 0;
  if (num >= 100_000_000) return `${(num / 100_000_000).toFixed(1)}亿次播放`;
  if (num >= 10_000) return `${(num / 10_000).toFixed(1)}万次播放`;
  if (num > 0) return `${num}次播放`;
  return '网易云精选';
}

function parseNeSong(v, fallbackArt = '') {
  const rawId = Number(v?.id);
  const name = String(v?.name || '').trim();
  if (!Number.isFinite(rawId) || rawId <= 0 || !name) return null;

  const artistsArr = Array.isArray(v?.ar) ? v.ar : Array.isArray(v?.artists) ? v.artists : [];
  const artist = artistsArr
    .map((a) => String(a?.name || '').trim())
    .filter(Boolean)
    .join(' / ');
  const firstArtistId = artistsArr[0]?.id ? String(artistsArr[0].id) : undefined;

  const al = v?.al || v?.album || {};
  const album = String(al?.name || '').trim();
  const albumId = al?.id ? String(al.id) : undefined;
  const discRaw = Number(v?.cd || 0);
  const discNumber = Number.isFinite(discRaw) && discRaw > 0 ? Math.trunc(discRaw) : undefined;
  const noRaw = Number(v?.no || 0);
  const trackNumber = Number.isFinite(noRaw) && noRaw > 0 ? Math.trunc(noRaw) : undefined;
  const artworkUrl =
    upgradeCover(al?.picUrl, 480) ||
    upgradeCover(al?.blurPicUrl, 480) ||
    upgradeCover(v?.picUrl, 480) ||
    upgradeCover(fallbackArt, 480);

  const rawDur = Number(v?.dt ?? v?.duration ?? 0);
  const durationSec = rawDur > 1000 ? rawDur / 1000 : rawDur;

  const traits = [];
  if (v?.hr) traits.push('hi-res');
  else if (v?.sq) traits.push('lossless');
  if (Number(v?.fee) === 1) traits.push('vip');

  return {
    id: `ne:${rawId}`,
    rawId: String(rawId),
    backend: 'netease',
    title: name,
    artist: artist || '未知艺人',
    artistId: firstArtistId,
    album,
    albumId,
    discNumber,
    trackNumber,
    durationSec: Math.round(durationSec),
    artworkUrl,
    traits,
  };
}

async function neFetchJson(url, { method = 'GET', form, cookie, timeoutMs = 10000 } = {}) {
  const headers = {
    'User-Agent': DEFAULT_UA,
    Referer: NE_REFERER,
    Origin: 'https://music.163.com',
    Cookie: buildCookieHeader(cookie),
  };
  const init = {
    method,
    headers,
    signal: AbortSignal.timeout(timeoutMs),
  };
  if (form) {
    headers['Content-Type'] = 'application/x-www-form-urlencoded; charset=UTF-8';
    init.body = new URLSearchParams(form).toString();
  }
  const resp = await fetch(url, init);
  if (!resp.ok) throw new Error(`网易云接口 HTTP ${resp.status}`);
  return resp.json();
}

/* ==================== Account & QR Login ==================== */

export async function startNeteaseQrLogin() {
  const ts = Date.now();
  const json = await neFetchJson(`https://music.163.com/api/login/qrcode/unikey?type=1&timestamp=${ts}`);
  const unikey = String(json?.unikey || '').trim();
  if (!unikey) throw new Error('获取网易云登录二维码 Key 失败');
  const qrUrl = `https://music.163.com/login?codekey=${unikey}`;
  const qrDataUrl = await QRCode.toDataURL(qrUrl, {
    width: 240,
    margin: 2,
    color: { dark: '#111116', light: '#ffffff' },
  });
  return {
    unikey,
    qrUrl,
    qrDataUrl,
    code: 801,
    message: '请使用网易云音乐 App 扫码登录',
  };
}

export async function pollNeteaseQrLogin(unikey) {
  const ts = Date.now();
  const url = `https://music.163.com/api/login/qrcode/client/login?key=${encodeURIComponent(unikey)}&type=1&timestamp=${ts}`;
  const resp = await fetch(url, {
    headers: {
      'User-Agent': DEFAULT_UA,
      Referer: NE_REFERER,
      Cookie: NE_BASE_COOKIE,
    },
    signal: AbortSignal.timeout(8000),
  });
  const setCookies = typeof resp.headers.getSetCookie === 'function' ? resp.headers.getSetCookie() : [];
  const json = await resp.json();
  const rawLines = [...setCookies];
  if (typeof json?.cookie === 'string' && json.cookie.trim()) {
    rawLines.push(json.cookie);
  }
  const code = Number(json?.code || 0);
  const fallbackMessages = {
    800: '二维码已过期，请点击刷新',
    801: '等待网易云音乐 App 扫码…',
    802: '已扫码，请在手机端确认登录',
    803: '登录成功！正在同步账号与歌单…',
  };
  const message = String(json?.message || fallbackMessages[code] || '等待扫码响应…');
  const normalized = normalizeNeteaseCookie(rawLines.join('\n'));
  const cookie = code === 803 && hasMusicUCookie(normalized) ? normalized : '';
  return { code, message, cookie };
}

function parseVipInfo(vipJson, fallbackVipType) {
  const data = vipJson?.data || vipJson || {};
  const redLvl = Math.max(0, Number(data?.redVipLevel || 0));
  const redplus = Boolean(data?.redplus?.rights);
  const assoc = Boolean(data?.associator?.rights);
  const pkg = Boolean(data?.musicPackage?.rights);
  const assocCode = Number(data?.associator?.vipCode || 0);
  const isVip = redplus || assoc || pkg || fallbackVipType >= 11;

  const baseName = redplus
    ? '黑胶 SVIP'
    : assoc || fallbackVipType >= 11 || assocCode >= 100
      ? '黑胶 VIP'
      : pkg || fallbackVipType > 0
        ? '音乐包'
        : '普通用户';
  const vipLabel = redLvl > 0 && isVip ? `${baseName} Lv.${redLvl}` : baseName;
  return { isVip, vipLevel: redLvl, vipLabel };
}

export async function verifyNeteaseAccount(rawCookie) {
  const norm = normalizeNeteaseCookie(rawCookie);
  if (!hasMusicUCookie(norm)) {
    return {
      loggedIn: false,
      uid: 0,
      nickname: '',
      avatarUrl: '',
      isVip: false,
      vipLabel: '',
      message: '未登录网易云账号（游客模式仍可浏览榜单与试听免费曲目）',
    };
  }

  const [acctRes, vipRes] = await Promise.allSettled([
    neFetchJson('https://music.163.com/api/nuser/account/get', { cookie: norm, timeoutMs: 8000 }),
    neFetchJson('https://music.163.com/api/music-vip-membership/front/vip/info', { cookie: norm, timeoutMs: 8000 }),
  ]);

  if (acctRes.status !== 'fulfilled') {
    throw new Error(acctRes.reason?.message || '网易云账号校验失败');
  }
  const json = acctRes.value || {};
  const profile = json.profile && typeof json.profile === 'object' ? json.profile : null;
  const account = json.account && typeof json.account === 'object' ? json.account : null;
  const isAnon = Boolean(account?.anonimousUser);
  const uid = Number(profile?.userId || (!isAnon ? account?.id : 0) || 0);

  if (!uid) {
    return {
      loggedIn: false,
      uid: 0,
      nickname: '',
      avatarUrl: '',
      isVip: false,
      vipLabel: '',
      message: 'Cookie 已过期或无效，请重新扫码登录或粘贴最新 MUSIC_U',
    };
  }

  const nickname = String(profile?.nickname || account?.userName || '网易云用户');
  const avatarUrl = upgradeCover(profile?.avatarUrl || '', 160);
  const vipType = Number(profile?.vipType ?? account?.vipType ?? 0);
  const vipInfo = parseVipInfo(vipRes.status === 'fulfilled' ? vipRes.value : {}, vipType);

  return {
    loggedIn: true,
    uid,
    nickname,
    avatarUrl,
    ...vipInfo,
    message: `已登录：${nickname} · ${vipInfo.vipLabel} (UID ${uid})`,
  };
}

/* ==================== Home / Playlists / Search / Detail ==================== */

export async function fetchNeteaseHome(cookie) {
  const hasLogin = hasMusicUCookie(cookie);
  const [persRes, topRes, newSongRes, newAlbRes, hotPlRes] = await Promise.allSettled([
    neFetchJson('https://music.163.com/api/personalized/playlist?limit=12', { method: 'POST', form: {}, cookie }),
    neFetchJson('https://music.163.com/api/toplist', { cookie }),
    neFetchJson('https://music.163.com/api/personalized/newsong?limit=12', { method: 'POST', form: {}, cookie }),
    neFetchJson('https://music.163.com/api/album/new?limit=12&offset=0', { cookie }),
    neFetchJson('https://music.163.com/api/playlist/list?cat=%E5%85%A8%E9%83%A8&order=hot&limit=12&offset=0', {
      cookie,
    }),
  ]);

  const shelves = [];

  // 1. Top Picks
  const topItems = [];
  if (hasLogin) {
    topItems.push({
      id: 'daily',
      kind: 'ne-daily',
      backend: 'netease',
      title: '每日歌曲推荐',
      subtitle: '根据你的网易云听歌口味定制',
      badge: '每日推荐',
      artworkUrl: 'https://p1.music.126.net/6y-UleORITEDbvrOLV0Q8A==/5639395138885805.jpg?param=480y480',
    });
  }
  if (persRes.status === 'fulfilled' && Array.isArray(persRes.value?.result)) {
    for (const item of persRes.value.result.slice(0, 12)) {
      if (!item?.id) continue;
      topItems.push({
        id: String(item.id),
        kind: 'ne-playlist',
        backend: 'netease',
        title: String(item.name || ''),
        subtitle: String(item.copywriter || formatPlayCount(item.playCount)),
        badge: '推荐歌单',
        artworkUrl: upgradeCover(item.picUrl, 480),
      });
    }
  }
  if (topItems.length) {
    shelves.push({
      id: 'ne-top-picks',
      title: '为你推荐 · 网易云精选',
      subtitle: '个性化推荐与热门精选歌单',
      layout: 'hero',
      items: topItems,
    });
  }

  // 2. Recommended New Songs (track grid)
  const songItems = [];
  if (newSongRes.status === 'fulfilled' && Array.isArray(newSongRes.value?.result)) {
    for (const item of newSongRes.value.result.slice(0, 12)) {
      const tr = parseNeSong(item?.song, item?.picUrl);
      if (tr) songItems.push(tr);
    }
  }
  if (songItems.length) {
    shelves.push({
      id: 'ne-new-songs',
      title: '推荐新音乐',
      subtitle: '点击即可直连播放并加载逐字歌词',
      layout: 'tracks',
      tracks: songItems,
    });
  }

  // 3. Official Toplists
  if (topRes.status === 'fulfilled' && Array.isArray(topRes.value?.list)) {
    const chartItems = topRes.value.list.slice(0, 12).map((item) => ({
      id: String(item.id),
      kind: 'ne-playlist',
      backend: 'netease',
      title: String(item.name || ''),
      subtitle: String(item.updateFrequency || '官方榜单'),
      badge: '官方榜',
      artworkUrl: upgradeCover(item.coverImgUrl, 480),
    }));
    if (chartItems.length) {
      shelves.push({
        id: 'ne-toplists',
        title: '官方排行榜',
        subtitle: '飙升榜 · 新歌榜 · 热歌榜 · 原创榜',
        layout: 'cards',
        items: chartItems,
      });
    }
  }

  // 4. New Albums
  if (newAlbRes.status === 'fulfilled' && Array.isArray(newAlbRes.value?.albums)) {
    const albItems = newAlbRes.value.albums.slice(0, 12).map((item) => ({
      id: String(item.id),
      kind: 'ne-album',
      backend: 'netease',
      title: String(item.name || ''),
      subtitle: String(item.artist?.name || '新碟首发'),
      badge: '新碟',
      artworkUrl: upgradeCover(item.picUrl || item.blurPicUrl, 480),
    }));
    if (albItems.length) {
      shelves.push({
        id: 'ne-new-albums',
        title: '新碟首发',
        subtitle: '网易云最新发行专辑',
        layout: 'cards',
        items: albItems,
      });
    }
  }

  // 5. Hot Community Playlists
  if (hotPlRes.status === 'fulfilled' && Array.isArray(hotPlRes.value?.playlists)) {
    const hotItems = hotPlRes.value.playlists.slice(0, 12).map((item) => ({
      id: String(item.id),
      kind: 'ne-playlist',
      backend: 'netease',
      title: String(item.name || ''),
      subtitle: `by ${item.creator?.nickname || '网友精选'}`,
      badge: '歌单广场',
      artworkUrl: upgradeCover(item.coverImgUrl, 480),
    }));
    if (hotItems.length) {
      shelves.push({
        id: 'ne-hot-playlists',
        title: '网友精选碟',
        subtitle: '按热度实时更新',
        layout: 'cards',
        items: hotItems,
      });
    }
  }

  return { backend: 'netease', shelves };
}

export async function fetchNeteaseUserPlaylists(uid, cookie) {
  if (!uid || !hasMusicUCookie(cookie)) return [];
  const json = await neFetchJson(
    `https://music.163.com/api/user/playlist?uid=${encodeURIComponent(uid)}&limit=100&offset=0`,
    { cookie }
  );
  const arr = Array.isArray(json?.playlist) ? json.playlist : [];
  return arr
    .filter((item) => item?.id)
    .map((item) => ({
      id: String(item.id),
      kind: 'ne-playlist',
      backend: 'netease',
      title: String(item.name || '网易云歌单'),
      subtitle: `${Number(item.trackCount || 0)} 首歌曲`,
      description: String(item.description || ''),
      artworkUrl: upgradeCover(item.coverImgUrl, 480),
      badge: Number(item.specialType) === 5 ? '我喜欢' : '网易云歌单',
      trackCount: Number(item.trackCount || 0),
    }));
}

async function fetchSongsDetailBatch(ids, cookie) {
  const unique = [...new Set(ids.map((id) => Number(id)).filter((n) => Number.isFinite(n) && n > 0))].slice(0, 500);
  if (!unique.length) return [];
  const out = [];
  for (let i = 0; i < unique.length; i += 200) {
    const chunk = unique.slice(i, i + 200);
    const cParam = JSON.stringify(chunk.map((id) => ({ id })));
    try {
      const json = await neFetchJson('https://music.163.com/api/v3/song/detail', {
        method: 'POST',
        form: { c: cParam },
        cookie,
      });
      for (const s of json?.songs || []) {
        const parsed = parseNeSong(s);
        if (parsed) out.push(parsed);
      }
    } catch {
      // keep already hydrated tracks
    }
  }
  return out;
}

export async function fetchNeteaseDetail(kind, id, titleHint = '', cookie = '') {
  if (kind === 'ne-daily') {
    if (!hasMusicUCookie(cookie)) {
      throw new Error('请先在设置中扫码或粘贴 Cookie 登录网易云账号');
    }
    const json = await neFetchJson('https://music.163.com/api/v3/discovery/recommend/songs', { cookie });
    const rawArr = json?.data?.dailySongs || json?.recommend || [];
    const tracks = rawArr.map((v) => parseNeSong(v)).filter(Boolean);
    return {
      id: 'daily',
      kind: 'ne-daily',
      backend: 'netease',
      title: '每日歌曲推荐',
      subtitle: `网易云每日定制 · ${tracks.length} 首歌曲`,
      description: '根据你的听歌口味每日 6:00 更新',
      artworkUrl: tracks[0]?.artworkUrl || '',
      tracks,
    };
  }

  if (kind === 'ne-album') {
    const json = await neFetchJson(`https://music.163.com/api/v1/album/${encodeURIComponent(id)}`, { cookie });
    const alb = json?.album || {};
    const artworkUrl = upgradeCover(alb.picUrl, 600);
    const tracks = (json?.songs || []).map((v) => parseNeSong(v, artworkUrl)).filter(Boolean);
    return {
      id: String(id),
      kind: 'ne-album',
      backend: 'netease',
      title: String(alb.name || titleHint || '网易云专辑'),
      subtitle: String(alb.artist?.name || '网易云专辑'),
      description: String(alb.description || ''),
      artworkUrl,
      tracks,
    };
  }

  if (kind === 'ne-artist') {
    const json = await neFetchJson(`https://music.163.com/api/v1/artist/${encodeURIComponent(id)}`, { cookie });
    const artist = json?.artist || {};
    const artworkUrl = upgradeCover(artist.picUrl || artist.img1v1Url, 600);
    const tracks = (json?.hotSongs || []).map((v) => parseNeSong(v)).filter(Boolean);
    return {
      id: String(id),
      kind: 'ne-artist',
      backend: 'netease',
      title: String(artist.name || titleHint || '网易云艺人'),
      subtitle: `网易云艺人 · ${tracks.length} 首热门歌曲`,
      description: String(artist.briefDesc || ''),
      artworkUrl,
      tracks,
    };
  }

  // Default: ne-playlist
  const json = await neFetchJson(
    `https://music.163.com/api/v6/playlist/detail?id=${encodeURIComponent(id)}&n=500&s=0`,
    { cookie }
  );
  const pl = json?.playlist;
  if (!pl) throw new Error('未能加载网易云歌单详情');

  const inlineTracks = (pl.tracks || []).map((v) => parseNeSong(v)).filter(Boolean);
  const inlineMap = new Map(inlineTracks.map((t) => [t.rawId, t]));
  const orderedIds = (pl.trackIds || [])
    .map((item) => String(item?.id || ''))
    .filter((s) => /^\d+$/.test(s))
    .slice(0, 500);
  const missingIds = orderedIds.filter((tid) => !inlineMap.has(tid));

  if (missingIds.length > 0) {
    const hydrated = await fetchSongsDetailBatch(missingIds, cookie);
    for (const t of hydrated) {
      if (!inlineMap.has(t.rawId)) inlineMap.set(t.rawId, t);
    }
  }

  const tracks = orderedIds.length
    ? orderedIds.map((tid) => inlineMap.get(tid)).filter(Boolean)
    : inlineTracks;

  return {
    id: String(id),
    kind: 'ne-playlist',
    backend: 'netease',
    title: String(pl.name || titleHint || '网易云歌单'),
    subtitle: `${pl.creator?.nickname || '网易云歌单'} · ${tracks.length} 首歌曲`,
    description: String(pl.description || ''),
    artworkUrl: upgradeCover(pl.coverImgUrl, 600),
    tracks,
  };
}

export async function searchNeteaseCatalog(query, cookie = '') {
  const q = String(query || '').trim();
  if (!q) return { songs: [], playlists: [], albums: [], artists: [] };

  const enc = encodeURIComponent(q);
  const [rSongs, rPlaylists, rAlbums, rArtists] = await Promise.allSettled([
    neFetchJson(`https://music.163.com/api/cloudsearch/pc?s=${enc}&type=1&limit=20&offset=0`, {
      method: 'POST',
      form: {},
      cookie,
    }),
    neFetchJson(`https://music.163.com/api/cloudsearch/pc?s=${enc}&type=1000&limit=10&offset=0`, {
      method: 'POST',
      form: {},
      cookie,
    }),
    neFetchJson(`https://music.163.com/api/cloudsearch/pc?s=${enc}&type=10&limit=10&offset=0`, {
      method: 'POST',
      form: {},
      cookie,
    }),
    neFetchJson(`https://music.163.com/api/cloudsearch/pc?s=${enc}&type=100&limit=8&offset=0`, {
      method: 'POST',
      form: {},
      cookie,
    }),
  ]);

  const songs =
    rSongs.status === 'fulfilled'
      ? (rSongs.value?.result?.songs || []).map((v) => parseNeSong(v)).filter(Boolean)
      : [];

  const playlists =
    rPlaylists.status === 'fulfilled'
      ? (rPlaylists.value?.result?.playlists || [])
          .filter((v) => v?.id)
          .map((v) => ({
            id: String(v.id),
            kind: 'ne-playlist',
            backend: 'netease',
            title: String(v.name || ''),
            subtitle: String(v.creator?.nickname || '网易云歌单'),
            badge: '歌单',
            artworkUrl: upgradeCover(v.coverImgUrl, 480),
          }))
      : [];

  const albums =
    rAlbums.status === 'fulfilled'
      ? (rAlbums.value?.result?.albums || [])
          .filter((v) => v?.id)
          .map((v) => ({
            id: String(v.id),
            kind: 'ne-album',
            backend: 'netease',
            title: String(v.name || ''),
            subtitle: String(v.artist?.name || '网易云专辑'),
            badge: '专辑',
            artworkUrl: upgradeCover(v.picUrl || v.blurPicUrl, 480),
          }))
      : [];

  const artists =
    rArtists.status === 'fulfilled'
      ? (rArtists.value?.result?.artists || [])
          .filter((v) => v?.id)
          .map((v) => ({
            id: String(v.id),
            kind: 'ne-artist',
            backend: 'netease',
            title: String(v.name || ''),
            subtitle: v.albumSize ? `艺人 · ${v.albumSize} 张专辑` : '网易云艺人',
            badge: '艺人',
            artworkUrl: upgradeCover(v.img1v1Url || v.picUrl, 480),
          }))
      : [];

  return { songs, playlists, albums, artists };
}

/* ==================== Audio Stream Resolver ==================== */

const NE_LEVEL_CHAINS = {
  hires: ['hires', 'lossless', 'exhigh', 'standard'],
  lossless: ['lossless', 'exhigh', 'standard'],
  exhigh: ['exhigh', 'standard'],
  standard: ['standard'],
};

export async function resolveNeteaseStream(rawSongId, quality = 'lossless', cookie = '') {
  const sid = stripNeId(rawSongId);
  if (!/^\d+$/.test(sid)) throw new Error(`无效的网易云歌曲 ID: ${rawSongId}`);

  const levels = NE_LEVEL_CHAINS[quality] || NE_LEVEL_CHAINS.lossless;
  const idsJson = `[${sid}]`;

  for (const level of levels) {
    const encodeType = level === 'lossless' || level === 'hires' ? 'flac' : 'mp3';
    let hardBlocked = false;
    for (const endpoint of [
      'https://interface3.music.163.com/api/song/enhance/player/url/v1',
      'https://music.163.com/api/song/enhance/player/url/v1',
    ]) {
      try {
        const json = await neFetchJson(endpoint, {
          method: 'POST',
          form: { ids: idsJson, level, encodeType },
          cookie,
          timeoutMs: 8000,
        });
        const d = json?.data?.[0];
        if (d?.url && String(d.url).startsWith('http')) {
          const br = Number(d.br || 128000);
          const ext = String(d.type || encodeType).toLowerCase();
          const isTrial = Boolean(d.freeTrialInfo);
          const qualityLabel =
            ext === 'flac'
              ? level === 'hires'
                ? 'Hi-Res FLAC'
                : '无损 FLAC'
              : br >= 300000
                ? '极高 320k'
                : '标准音频';
          return {
            url: String(d.url).replace(/^http:\/\//i, 'https://'),
            referer: NE_REFERER,
            cookie: buildCookieHeader(cookie),
            ext,
            qualityLabel: isTrial ? `${qualityLabel} (试听)` : qualityLabel,
            bitrateKbps: Math.round(br / 1000),
            isTrial,
          };
        }
        // Authoritative response from primary NetEase API with explicit no-rights/copyright code -> short-circuit immediately!
        if (json?.code === 200 && d) {
          const itemCode = Number(d.code ?? 200);
          const itemFee = Number(d.fee ?? 0);
          if (itemCode === -110 || itemFee === 4) {
            hardBlocked = true;
          }
          break;
        }
      } catch {
        // try next endpoint/level
      }
    }
    if (hardBlocked) break;
  }

  throw new Error('该曲目在网易云需要黑胶 VIP 或受版权限制（可在设置中扫码登录解锁）');
}

/* ==================== Cloud Favorites / Like Sync (v4.0.1 iOS Parity) ==================== */

function extractNeteaseCsrf(cookie = '') {
  const m = String(cookie || '').match(/(?:^|;\s*)__csrf=([^;]+)/i);
  return m ? m[1].trim() : '';
}

export async function fetchNeteaseLikedIds(uid, cookie = '') {
  if (!uid || !hasMusicUCookie(cookie)) return [];
  try {
    const json = await neFetchJson(
      `https://music.163.com/api/song/like/get?uid=${encodeURIComponent(uid)}&timestamp=${Date.now()}`,
      { method: 'POST', form: { uid: String(uid) }, cookie, timeoutMs: 8000 }
    );
    const ids = Array.isArray(json?.ids) ? json.ids : [];
    return ids.map((id) => `ne:${id}`);
  } catch {
    return [];
  }
}

export async function fetchNeteaseLikedPlaylistTrackIds(playlistId, cookie = '') {
  const pid = String(playlistId || '').trim();
  if (!pid || !hasMusicUCookie(cookie)) {
    const err = new Error('请先登录网易云音乐账号');
    err.statusCode = 401;
    throw err;
  }
  const json = await neFetchJson(
    `https://music.163.com/api/v6/playlist/detail?id=${encodeURIComponent(pid)}&n=1000&s=0&timestamp=${Date.now()}`,
    { cookie, timeoutMs: 12000 }
  );
  const code = Number(json?.code ?? 200);
  if (code === 301 || code === 401) {
    const err = new Error('网易云登录态已过期，请重新登录');
    err.statusCode = 401;
    throw err;
  }
  const pl = json?.playlist;
  const trackIds = pl?.trackIds;
  if (!pl || !Array.isArray(trackIds)) {
    throw new Error('网易云喜欢歌单未返回曲目列表');
  }
  const ids = trackIds
    .map((item) => (item?.id != null ? String(item.id).trim() : ''))
    .filter((s) => /^\d+$/.test(s));
  const expectedCount = Number(pl.trackCount ?? ids.length);
  if (ids.length !== trackIds.length || expectedCount > ids.length) {
    throw new Error('网易云喜欢歌单曲目列表不完整');
  }
  return ids;
}

async function fetchNeteaseSongsDetailBatchFull(ids, cookie) {
  const unique = [...new Set(ids.map((id) => String(id)).filter((s) => /^\d+$/.test(s)))];
  if (!unique.length) return { tracks: [], failedChunks: 0 };
  const tracks = [];
  let failedChunks = 0;
  for (let i = 0; i < unique.length; i += 200) {
    const chunk = unique.slice(i, i + 200);
    const cParam = JSON.stringify(chunk.map((id) => ({ id: Number(id) })));
    try {
      const json = await neFetchJson('https://music.163.com/api/v3/song/detail', {
        method: 'POST',
        form: { c: cParam },
        cookie,
        timeoutMs: 12000,
      });
      for (const s of json?.songs || []) {
        const parsed = parseNeSong(s);
        if (parsed) tracks.push(parsed);
      }
    } catch {
      failedChunks += 1;
    }
  }
  return { tracks, failedChunks };
}

export async function fetchNeteaseUserLibraryOverview(uid, cookie = '', maxCount = 5000) {
  const uidNum = Number(uid);
  if (!Number.isFinite(uidNum) || uidNum <= 0 || !hasMusicUCookie(cookie)) {
    const err = new Error('请先登录网易云音乐账号');
    err.statusCode = 401;
    throw err;
  }

  const plJson = await neFetchJson(
    `https://music.163.com/api/user/playlist?uid=${encodeURIComponent(uidNum)}&limit=100&offset=0`,
    { cookie, timeoutMs: 10000 }
  );
  const plCode = Number(plJson?.code ?? 200);
  if (plCode === 301 || plCode === 401) {
    const err = new Error('网易云登录态已过期，请重新登录');
    err.statusCode = 401;
    throw err;
  }

  let likedPlaylistId = '';
  const createdPlaylists = [];
  const collectedPlaylists = [];
  for (const item of plJson?.playlist || []) {
    if (!item?.id) continue;
    const pid = String(item.id);
    const specialType = Number(item.specialType || 0);
    const creatorUid = Number(item.creator?.userId || 0);
    const creatorNick = String(item.creator?.nickname || '网易云歌单');
    const trackCount = Number(item.trackCount || 0);
    const name = String(item.name || '').trim();
    if (specialType === 5 && creatorUid === uidNum) {
      likedPlaylistId = pid;
      continue;
    }
    if (!name) continue;
    const card = {
      id: pid,
      kind: 'ne-playlist',
      backend: 'netease',
      title: name,
      subtitle: creatorUid === uidNum ? `${trackCount} 首 · 自建歌单` : `by ${creatorNick} · ${trackCount} 首`,
      description: String(item.description || ''),
      badge: creatorUid === uidNum ? '自建' : '收藏',
      artworkUrl: upgradeCover(item.coverImgUrl, 480),
      trackCount,
    };
    if (creatorUid === uidNum) createdPlaylists.push(card);
    else collectedPlaylists.push(card);
  }

  let orderedIds = [];
  if (likedPlaylistId) {
    try {
      orderedIds = await fetchNeteaseLikedPlaylistTrackIds(likedPlaylistId, cookie);
    } catch {
      orderedIds = [];
    }
  }
  if (!orderedIds.length) {
    const likeJson = await neFetchJson(
      `https://music.163.com/api/song/like/get?uid=${encodeURIComponent(uidNum)}&timestamp=${Date.now()}`,
      { method: 'POST', form: { uid: String(uidNum) }, cookie, timeoutMs: 10000 }
    );
    const code = Number(likeJson?.code ?? 200);
    if (code === 301 || code === 401) {
      const err = new Error('网易云登录态已过期，请重新登录');
      err.statusCode = 401;
      throw err;
    }
    if (!Array.isArray(likeJson?.ids)) {
      throw new Error('网易云喜欢列表返回缺少 ids 字段');
    }
    orderedIds = likeJson.ids.map((id) => String(id)).filter((s) => /^\d+$/.test(s));
  }

  if (!orderedIds.length) {
    return {
      likedContainerId: likedPlaylistId || null,
      likedDirId: null,
      likedTracks: [],
      createdPlaylists,
      collectedPlaylists,
      likedSongKeys: [],
      coverage: 'complete',
    };
  }

  const truncated = orderedIds.length > maxCount;
  const targetIds = truncated ? orderedIds.slice(0, maxCount) : orderedIds;
  const batch = await fetchNeteaseSongsDetailBatchFull(targetIds, cookie);
  const byId = new Map(batch.tracks.map((t) => [String(t.rawId), t]));
  const likedTracks = targetIds.map((id) => byId.get(id)).filter(Boolean);
  // 网易云 /api/v3/song/detail 会自然跳过已下架灰歌；仅当分片 HTTP 请求失败时降级为 partial
  const clean = batch.failedChunks === 0;
  const coverage = clean && !truncated ? 'complete' : clean && truncated ? 'capped' : 'partial';

  return {
    likedContainerId: likedPlaylistId || null,
    likedDirId: null,
    likedTracks,
    createdPlaylists,
    collectedPlaylists,
    likedSongKeys: orderedIds.map((sid) => `netease:song_id:${sid}`),
    coverage,
  };
}

export async function setNeteaseTrackLiked(rawSongId, like, uid, cookie = '', likedPlaylistId = '') {
  const sid = stripNeId(rawSongId);
  if (!/^\d+$/.test(sid) || !hasMusicUCookie(cookie)) {
    return { ok: false, reason: 'NOT_LOGGED_IN', message: '请先登录网易云音乐账号' };
  }

  let resolvedPid = String(likedPlaylistId || '').trim();
  if (!resolvedPid && uid) {
    try {
      const plJson = await neFetchJson(
        `https://music.163.com/api/user/playlist?uid=${encodeURIComponent(uid)}&limit=50&offset=0`,
        { cookie, timeoutMs: 7000 }
      );
      const likedPl = (plJson?.playlist || []).find(
        (p) => Number(p?.specialType) === 5 && Number(p?.creator?.userId) === Number(uid)
      ) || (plJson?.playlist || []).find((p) => Number(p?.specialType) === 5);
      if (likedPl?.id) resolvedPid = String(likedPl.id);
    } catch {}
  }

  const csrf = extractNeteaseCsrf(cookie);
  const ts = Date.now();
  let playlistOpSucceeded = false;
  let radioSucceeded = false;
  let lastErrorMsg = '';

  // 1) 首选 /api/playlist/tracks 直接写入/移除「我喜欢的音乐」歌单（实时生效，无缓存延迟）
  if (resolvedPid) {
    try {
      const plUrl = `https://music.163.com/api/playlist/tracks?timestamp=${ts}${csrf ? `&csrf_token=${encodeURIComponent(csrf)}` : ''}`;
      const res = await neFetchJson(plUrl, {
        method: 'POST',
        form: {
          op: like ? 'add' : 'del',
          pid: resolvedPid,
          trackIds: `[${sid}]`,
          tracks: `[${sid}]`,
        },
        cookie,
        timeoutMs: 10000,
      });
      const code = Number(res?.code ?? res?.body?.code ?? -1);
      if (code === 301 || code === 401) {
        return { ok: false, reason: 'EXPIRED', message: '网易云登录态失效，请重新登录' };
      }
      if (code === 200 || (like && code === 502)) {
        playlistOpSucceeded = true;
      } else {
        lastErrorMsg = res?.message || res?.msg || `歌单写入失败 (code ${code})`;
      }
    } catch (err) {
      lastErrorMsg = err?.message || '歌单写入失败';
    }
  }

  // 2) 同步调用 /api/radio/like
  try {
    const radioUrl = `https://music.163.com/api/radio/like?alg=itembased&trackId=${encodeURIComponent(sid)}&like=${like ? 'true' : 'false'}&time=25&timestamp=${ts}${csrf ? `&csrf_token=${encodeURIComponent(csrf)}` : ''}`;
    const res = await neFetchJson(radioUrl, {
      method: 'POST',
      form: {
        trackId: sid,
        like: like ? 'true' : 'false',
        alg: 'itembased',
        time: '25',
      },
      cookie,
      timeoutMs: 10000,
    });
    const code = Number(res?.code ?? -1);
    if (code === 301 || code === 401) {
      return { ok: false, reason: 'EXPIRED', message: '网易云登录态失效，请重新登录' };
    }
    if (code === 200) {
      radioSucceeded = true;
    } else if (!lastErrorMsg) {
      lastErrorMsg = res?.message || res?.msg || `网易云同步喜欢失败 (code ${code})`;
    }
  } catch (err) {
    if (!lastErrorMsg) lastErrorMsg = err?.message || 'NETEASE_LIKE_FAILED';
  }

  if (!playlistOpSucceeded && !radioSucceeded) {
    return { ok: false, reason: 'NETEASE_LIKE_FAILED', message: lastErrorMsg || '网易云同步喜欢未生效' };
  }

  // 3) 实时歌单 detail 回查确认
  if (resolvedPid) {
    try {
      const liveIds = await fetchNeteaseLikedPlaylistTrackIds(resolvedPid, cookie);
      const present = liveIds.includes(sid);
      if (Boolean(like) === present) {
        return { ok: true, method: playlistOpSucceeded ? 'playlist_tracks' : 'radio_like', verified: true };
      }
    } catch {}
  }

  return { ok: true, method: playlistOpSucceeded ? 'playlist_tracks' : 'radio_like', verified: false };
}

/* ==================== Immersive Artist & Album Profiles (1:1 iOS v4.0.1) ==================== */

export async function fetchNeteaseArtistProfile(id, nameHint = '', cookie = '') {
  let resolvedId = String(id || '').trim().replace(/^ne-artist:|^ne:/i, '');
  const cleanHint = String(nameHint || '').trim();
  if (!/^\d+$/.test(resolvedId) && cleanHint) {
    const normQ = normalizeMatchToken(cleanHint);
    const sr = await searchNeteaseCatalog(cleanHint, cookie);
    const hit =
      (sr.artists || []).find((a) => normalizeMatchToken(a.title) === normQ) ||
      (sr.artists || [])[0];
    if (hit?.id && /^\d+$/.test(String(hit.id))) {
      resolvedId = String(hit.id);
    }
  }
  if (!/^\d+$/.test(resolvedId)) {
    throw new Error('未找到该网易云艺人信息');
  }

  const encId = encodeURIComponent(resolvedId);
  const [baseRes, albumsRes, descRes] = await Promise.allSettled([
    neFetchJson(`https://music.163.com/api/v1/artist/${encId}`, { cookie, timeoutMs: 10000 }),
    neFetchJson(`https://music.163.com/api/artist/albums/${encId}?limit=50&offset=0`, { cookie, timeoutMs: 10000 }),
    neFetchJson(`https://music.163.com/api/artist/desc?id=${encId}`, { cookie, timeoutMs: 8000 }),
  ]);

  const baseJson = baseRes.status === 'fulfilled' ? baseRes.value : null;
  const albumsJson = albumsRes.status === 'fulfilled' ? albumsRes.value : null;
  const descJson = descRes.status === 'fulfilled' ? descRes.value : null;
  if (!baseJson && !albumsJson && !descJson) {
    throw new Error('加载网易云艺人资料失败，请稍后重试');
  }

  const artistObj = baseJson?.artist || {};
  const name = String(artistObj.name || '').trim() || cleanHint || '网易云艺人';
  const heroArt = upgradeCover(artistObj.picUrl || artistObj.img1v1Url || '', 900);
  const topSongs = (baseJson?.hotSongs || []).map((s) => parseNeSong(s)).filter(Boolean);

  const bioParts = [];
  const brief = cleanEditorialText(descJson?.briefDesc || artistObj.briefDesc || '');
  if (brief) bioParts.push(brief);
  if (Array.isArray(descJson?.introduction)) {
    for (const item of descJson.introduction.slice(0, 4)) {
      const ti = cleanEditorialText(item?.ti || '');
      const txt = cleanEditorialText(item?.txt || '');
      if (txt) bioParts.push(ti ? `${ti}\n${txt}` : txt);
    }
  }
  const biography = bioParts.join('\n\n') || null;

  const allAlbumCards = (albumsJson?.hotAlbums || [])
    .map((item) => {
      const aid = item?.id ? String(item.id) : '';
      const title = String(item?.name || '').trim();
      if (!aid || !title) return null;
      const formatted = formatChineseDateFromMillis(item?.publishTime);
      const subType = String(item?.type || item?.subType || '').trim();
      return {
        id: aid,
        kind: 'ne-album',
        backend: 'netease',
        title,
        subtitle: name,
        description: subType || undefined,
        badge: subType || '专辑',
        artworkUrl: upgradeCover(item?.picUrl || item?.blurPicUrl || '', 600),
        trackCount: Number(item?.size || 0) || undefined,
        releaseDate: formatted.date || undefined,
        releaseYear: formatted.year || undefined,
        artistId: resolvedId,
      };
    })
    .filter(Boolean);

  const classified = classifyArtistReleases(allAlbumCards);
  const finalHero =
    heroArt || classified.latestRelease?.artworkUrl || topSongs[0]?.artworkUrl || '';

  return {
    id: resolvedId,
    backend: 'netease',
    name,
    artworkUrl: finalHero,
    originPlace: null,
    birthDate: null,
    genre: null,
    biography,
    latestRelease: classified.latestRelease,
    topSongs,
    essentialAlbums: classified.essentialAlbums,
    albums: classified.albums,
    singlesAndEPs: classified.singlesAndEPs,
  };
}

export async function fetchNeteaseAlbumProfile(id, titleHint = '', artistHint = '', cookie = '') {
  let resolvedId = String(id || '').trim().replace(/^ne-album:|^ne:/i, '');
  const cleanTitle = String(titleHint || '').trim();
  const cleanArtist = String(artistHint || '').trim();
  if (!/^\d+$/.test(resolvedId)) {
    const q = `${cleanTitle} ${cleanArtist}`.trim();
    if (q) {
      const sr = await searchNeteaseCatalog(q, cookie);
      const normTitle = normalizeMatchToken(cleanTitle);
      const normArtist = normalizeMatchToken(cleanArtist);
      const hit =
        (sr.albums || []).find((c) => {
          const ct = normalizeMatchToken(c.title);
          const ca = normalizeMatchToken(c.subtitle);
          const titleOk = normTitle && (ct === normTitle || ct.includes(normTitle) || normTitle.includes(ct));
          const artistOk = !normArtist || ca === normArtist || ca.includes(normArtist) || normArtist.includes(ca);
          return titleOk && artistOk;
        }) ||
        (sr.albums || []).find((c) => normTitle && normalizeMatchToken(c.title).includes(normTitle)) ||
        (sr.albums || [])[0];
      if (hit?.id && /^\d+$/.test(String(hit.id))) {
        resolvedId = String(hit.id);
      }
    }
  }
  if (!/^\d+$/.test(resolvedId)) {
    throw new Error('未找到该网易云专辑信息');
  }

  const json = await neFetchJson(`https://music.163.com/api/v1/album/${encodeURIComponent(resolvedId)}`, {
    cookie,
    timeoutMs: 10000,
  });
  const alb = json?.album || {};
  const art = upgradeCover(alb.picUrl || alb.blurPicUrl || '', 800);
  const tracks = (json?.songs || []).map((s) => parseNeSong(s, art)).filter(Boolean);
  const artistName = String(alb?.artist?.name || '').trim() || cleanArtist || '网易云艺人';
  const artistId = alb?.artist?.id ? String(alb.artist.id) : undefined;
  const formatted = formatChineseDateFromMillis(alb.publishTime);
  const company = String(alb.company || '').trim();
  const desc = cleanEditorialText(alb.description || '');
  const isHiRes = tracks.some((t) => (t.traits || []).includes('hi-res'));
  const isLossless = isHiRes || tracks.some((t) => (t.traits || []).includes('lossless'));

  return {
    id: resolvedId,
    backend: 'netease',
    title: String(alb.name || '').trim() || cleanTitle || '网易云专辑',
    artist: artistName,
    artistId,
    artworkUrl: art || tracks[0]?.artworkUrl || '',
    genre: null,
    releaseYear: formatted.year,
    releaseDate: formatted.date,
    recordLabel: company || null,
    copyright: company ? `℗ ${formatted.year || ''} ${company}`.trim() : null,
    editorialNotes: desc || null,
    isLossless,
    isHiRes,
    trackCount: Math.max(Number(alb.size || 0), tracks.length),
    tracks,
  };
}
