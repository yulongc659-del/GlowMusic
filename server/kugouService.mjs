import crypto from 'node:crypto';
import {
  classifyArtistReleases,
  cleanEditorialText,
  formatChineseDate,
  normalizeMatchToken,
} from './catalogProfileHelpers.mjs';
import { loadSettings, saveSettings } from './settingsStore.mjs';

const LITE_APPID = 3116;
const LITE_CLIENTVER = 11440;
const SRC_APPID = 2919;
const LITE_SALT = 'LnT6xpN3khm36zse0QzvmgTZ3waWdRSA';
const WEB_SALT = 'NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt';
const LITE_SIGN_KEY_SALT = '185672dd44712f60bb1736df5a377e82';
const DEFAULT_UA = 'Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi';
const UNPLAYABLE_EXTS = new Set(['kgm', 'vpr', 'ogg', 'ape']);

function md5Hex(input) {
  return crypto.createHash('md5').update(String(input), 'utf8').digest('hex');
}

export function signatureAndroid(params, body = '') {
  const joined = Object.keys(params)
    .sort()
    .map((k) => `${k}=${params[k] ?? ''}`)
    .join('');
  return md5Hex(`${LITE_SALT}${joined}${body}${LITE_SALT}`);
}

export function signatureWeb(params, body = '') {
  const joined = Object.keys(params)
    .sort()
    .map((k) => `${k}=${params[k] ?? ''}`)
    .join('');
  return md5Hex(`${WEB_SALT}${joined}${body}${WEB_SALT}`);
}

function signKey(hash, mid, userid) {
  return md5Hex(`${hash}${LITE_SIGN_KEY_SALT}${LITE_APPID}${mid}${userid}`);
}

function buildUrl(base, params) {
  const url = new URL(base);
  for (const k of Object.keys(params).sort()) {
    url.searchParams.set(k, String(params[k] ?? ''));
  }
  return url.toString();
}

function androidHeaders(dfid, mid, ts, extra = {}) {
  return {
    'User-Agent': DEFAULT_UA,
    dfid,
    mid,
    clienttime: String(ts),
    'kg-rc': '1',
    'kg-thash': '5d816a0',
    'kg-rec': '1',
    'kg-rf': 'B9EDA08A64250DEFFBCADDEE00F8F25F',
    ...extra,
  };
}

function decodeHtmlEntities(s) {
  return String(s || '')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, ' ');
}

function stripHtmlTags(s) {
  return decodeHtmlEntities(String(s || '').replace(/<[^>]+>/g, '')).trim();
}

function upgradeHttps(raw) {
  const u = String(raw || '')
    .replace(/\{size\}/g, '480')
    .replace(/\/custom\/150\//g, '/custom/400/')
    .trim();
  if (!u) return '';
  if (u.startsWith('http://')) return `https://${u.slice(7)}`;
  if (u.startsWith('//')) return `https:${u}`;
  return u;
}

export function stripKugouHash(raw) {
  return String(raw || '')
    .trim()
    .replace(/^kugou:/i, '')
    .toLowerCase();
}

function ensureDeviceMid() {
  const s = loadSettings();
  if (s.kugouMid && /^\d{15,40}$/.test(s.kugouMid)) {
    return s.kugouMid;
  }
  let digits = String(1 + Math.floor(Math.random() * 9));
  for (let i = 0; i < 30; i += 1) {
    digits += String(Math.floor(Math.random() * 10));
  }
  try {
    saveSettings({ kugouMid: digits });
  } catch {}
  return digits;
}

export function getKugouSessionFromSettings(settings = loadSettings()) {
  const token = String(settings?.kugouToken || '').trim();
  const userid = String(settings?.kugouUserId || '').trim();
  if (!token || !userid) return null;
  return {
    token,
    userid,
    nickname: String(settings?.kugouNickname || '').trim() || `酷狗概念版用户 ${userid}`,
    avatarUrl: upgradeHttps(settings?.kugouAvatarUrl || ''),
    dfid: String(settings?.kugouDfid || '').trim() || '-',
  };
}

let dfidInitPromise = null;

async function ensureDeviceDfid(sess = getKugouSessionFromSettings()) {
  const current = String(sess?.dfid || loadSettings()?.kugouDfid || '').trim();
  if (current && current !== '-') return current;
  if (dfidInitPromise) return dfidInitPromise;

  dfidInitPromise = (async () => {
    try {
      const ts = Math.floor(Date.now() / 1000);
      const mid = ensureDeviceMid();
      const userid = sess?.userid || '0';
      const bodyObj = { mid, uuid: '', appid: String(LITE_APPID), userid };
      const b64Body = Buffer.from(JSON.stringify(bodyObj), 'utf8').toString('base64');
      const params = {
        mid,
        uuid: '',
        appid: '1014',
        'p.token': '',
        platid: '4',
        clientver: '0',
        clienttime: String(ts),
        userid,
        dfid: '-',
      };
      params.signature = signatureWeb(params, b64Body);

      const resp = await fetch(buildUrl('https://userservice.kugou.com/risk/v1/r_register_dev', params), {
        method: 'POST',
        headers: {
          'User-Agent': DEFAULT_UA,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: b64Body,
        signal: AbortSignal.timeout(8000),
      });
      if (resp.ok) {
        const json = await resp.json();
        const newDfid = String(json?.data?.dfid || '').trim();
        if (newDfid && newDfid !== '-') {
          try {
            saveSettings({ kugouDfid: newDfid });
          } catch {}
          return newDfid;
        }
      }
    } catch {}
    return '-';
  })();

  try {
    return await dfidInitPromise;
  } finally {
    dfidInitPromise = null;
  }
}

/**
 * 解析手动输入的酷狗概念版凭证（支持 `token=...; userid=...` / `t=...; uid=...` / JSON）
 */
export function parseManualKugouCredentials(raw) {
  const trimmed = String(raw || '')
    .replace(/\r/g, '')
    .replace(/\n/g, '; ')
    .trim();
  if (!trimmed) return null;

  let token = '';
  let userid = '';
  let nickname = '';
  let avatarUrl = '';
  let dfid = String(loadSettings()?.kugouDfid || '-').trim() || '-';

  if (trimmed.startsWith('{')) {
    try {
      const obj = JSON.parse(trimmed);
      const inner = obj?.data && typeof obj.data === 'object' ? obj.data : obj;
      token = String(inner?.token || '').trim();
      if (inner?.userid != null) userid = String(inner.userid).trim();
      nickname = String(inner?.nickname || inner?.username || '').trim();
      avatarUrl = upgradeHttps(inner?.pic || '');
      if (inner?.dfid) dfid = String(inner.dfid).trim();
    } catch {
      return null;
    }
  } else {
    const cleaned = trimmed.replace(/^cookie:\s*/i, '').trim();
    for (const seg of cleaned.split(';')) {
      const eq = seg.indexOf('=');
      if (eq <= 0) continue;
      const k = seg.slice(0, eq).trim().toLowerCase();
      const v = seg.slice(eq + 1).trim();
      if (!v) continue;
      if (['token', 't', 'kugou_api_token'].includes(k)) token = v;
      else if (['userid', 'uid', 'kugou_userid'].includes(k) && v !== '0') userid = v;
      else if (k === 'dfid') dfid = v;
      else if (['nickname', 'username'].includes(k)) nickname = v;
    }
  }

  if (!token || !userid) return null;
  return {
    token,
    userid,
    nickname: nickname || `酷狗概念版用户 ${userid}`,
    avatarUrl,
    dfid: dfid || '-',
  };
}

/* ==================== Kugou Concept QR Login ==================== */

export async function startKugouQrLogin() {
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const params = {
    dfid: '-',
    mid,
    uuid: '-',
    appid: '1001',
    clientver: String(LITE_CLIENTVER),
    clienttime: String(ts),
    type: '1',
    plat: '4',
    srcappid: String(SRC_APPID),
    qrcode_txt: `https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=${LITE_APPID}&`,
  };
  params.signature = signatureWeb(params);

  const resp = await fetch(buildUrl('https://login-user.kugou.com/v2/qrcode', params), {
    headers: { 'User-Agent': DEFAULT_UA },
    signal: AbortSignal.timeout(10000),
  });
  const json = resp.ok ? await resp.json() : null;
  const d = json?.data;
  const qrcode = String(d?.qrcode || '').trim();
  const qrDataUrl = String(d?.qrcode_img || '').trim();
  if (!qrcode || !qrDataUrl) {
    return { ok: false, error: '酷狗概念版二维码生成失败，请稍后重试' };
  }
  const qrUrl = `https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=${LITE_APPID}&qrcode=${encodeURIComponent(qrcode)}`;
  return {
    ok: true,
    unikey: qrcode,
    key: qrcode,
    mode: 'kugou',
    qrUrl,
    qrDataUrl,
    message: '请使用「酷狗概念版」App 扫一扫登录',
  };
}

export async function pollKugouQrLogin(key) {
  const qrcode = String(key || '').trim();
  if (!qrcode) {
    return { ok: false, code: 800, message: '缺少二维码 key', loggedIn: false };
  }
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const params = {
    dfid: '-',
    mid,
    uuid: '-',
    plat: '4',
    appid: String(LITE_APPID),
    clientver: String(LITE_CLIENTVER),
    clienttime: String(ts),
    srcappid: String(SRC_APPID),
    qrcode,
  };
  params.signature = signatureWeb(params);

  const resp = await fetch(buildUrl('https://login-user.kugou.com/v2/get_userinfo_qrcode', params), {
    headers: { 'User-Agent': DEFAULT_UA },
    signal: AbortSignal.timeout(8000),
  });
  const json = resp.ok ? await resp.json() : null;
  const d = json?.data;
  if (!d) {
    return { ok: true, code: 801, message: '等待酷狗概念版扫码…', loggedIn: false };
  }

  const status = Number(d.status ?? 1);
  if (status === 0) {
    return { ok: true, code: 800, message: '酷狗二维码已过期，请重新生成', loggedIn: false };
  }
  if (status === 1) {
    return { ok: true, code: 801, message: '请使用酷狗概念版 App 扫一扫', loggedIn: false };
  }
  if (status === 2) {
    return { ok: true, code: 802, message: '已扫码，请在酷狗概念版点击确认登录', loggedIn: false };
  }
  if (status === 4) {
    const token = String(d.token || '').trim();
    const userid = d.userid != null ? String(d.userid).trim() : '';
    const nickname = String(d.nickname || '').trim() || `酷狗用户 ${userid}`;
    const avatarUrl = upgradeHttps(d.pic || '');
    if (!token || !userid) {
      return { ok: true, code: 800, message: '授权成功但未返回 token/userid，请重试', loggedIn: false };
    }
    const dfid = String(loadSettings()?.kugouDfid || '-').trim() || '-';
    return {
      ok: true,
      code: 803,
      message: '酷狗概念版扫码登录成功！',
      loggedIn: true,
      session: { token, userid, nickname, avatarUrl, dfid },
    };
  }
  return { ok: true, code: 801, message: '等待酷狗概念版扫码…', loggedIn: false };
}

/* ==================== Account Verify ==================== */

export async function verifyKugouAccount(sess = getKugouSessionFromSettings(), { strict = false } = {}) {
  if (!sess?.token || !sess?.userid) {
    return {
      loggedIn: false,
      userid: '',
      nickname: '',
      avatarUrl: '',
      isVip: false,
      vipLabel: '未登录',
      message: '未登录酷狗概念版（登录后可同步酷狗我喜欢与自建/收藏歌单）',
    };
  }

  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = sess.dfid || '-';
  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: String(LITE_CLIENTVER),
    clienttime: String(ts),
    token: sess.token,
    userid: sess.userid,
    busi_type: 'concept',
  };
  params.signature = signatureAndroid(params);

  let isVip = false;
  let vipLabel = '概念版普通账号';
  let message = `已连接：${sess.nickname} (UID ${sess.userid})`;
  let verifiedOk = false;

  try {
    const resp = await fetch(buildUrl('https://kugouvip.kugou.com/v1/get_union_vip', params), {
      headers: androidHeaders(dfid, mid, ts),
      signal: AbortSignal.timeout(8000),
    });
    if (resp.ok) {
      const json = await resp.json();
      const status = Number(json?.status ?? -1);
      const errCode = Number(json?.error_code ?? json?.errcode ?? 0);
      const isAuthFailure =
        errCode === 20018 ||
        errCode === 20001 ||
        errCode === 401 ||
        status === 0;
      if (isAuthFailure) {
        return {
          loggedIn: false,
          userid: '',
          nickname: '',
          avatarUrl: '',
          isVip: false,
          vipLabel: '登录失效',
          message: json?.error || json?.errmsg || '酷狗概念版登录凭证无效或已过期，请重新扫码登录',
        };
      }
      if (status === 1) {
        verifiedOk = true;
      }
      const d = json?.data || {};
      const busiList = Array.isArray(d.busi_vip) ? d.busi_vip : [];
      const activeConcept = busiList.find((x) => Number(x?.is_vip) === 1);
      if (Number(d.is_vip) === 1 || Number(d.vip_type) > 0 || activeConcept) {
        isVip = true;
        const endTime = String(
          activeConcept?.vip_end_time || d.vip_end_time || d.roam_end_time || ''
        ).slice(0, 10);
        vipLabel = endTime ? `概念版 VIP（至 ${endTime}）` : '概念版 VIP 生效中';
        message = `已连接：${sess.nickname} · ${vipLabel}`;
      }
    } else if (strict) {
      return {
        loggedIn: false,
        userid: '',
        nickname: '',
        avatarUrl: '',
        isVip: false,
        vipLabel: '校验失败',
        message: `酷狗凭证校验失败 (HTTP ${resp.status})`,
      };
    }
  } catch (err) {
    if (strict) {
      return {
        loggedIn: false,
        userid: '',
        nickname: '',
        avatarUrl: '',
        isVip: false,
        vipLabel: '校验失败',
        message: `无法连接酷狗校验凭证：${err?.message || '网络异常'}`,
      };
    }
  }

  if (strict && !verifiedOk) {
    return {
      loggedIn: false,
      userid: '',
      nickname: '',
      avatarUrl: '',
      isVip: false,
      vipLabel: '校验失败',
      message: '酷狗概念版凭证未通过校验，请核对 token 与 userid',
    };
  }

  return {
    loggedIn: true,
    userid: sess.userid,
    nickname: sess.nickname,
    avatarUrl: sess.avatarUrl,
    isVip,
    vipLabel,
    message,
  };
}

/* ==================== Song Parsers ==================== */

function parseUserPlaylistSong(v, fallbackArt = '') {
  const hash = String(v?.FileHash || v?.hash || '').trim().toLowerCase();
  if (!hash) return null;

  const rawName = stripHtmlTags(v?.name || v?.filename || '');
  let title = stripHtmlTags(v?.SongName || v?.OriSongName || v?.songname || '');
  let artist = '';
  let firstArtistId;
  if (Array.isArray(v?.singerinfo) && v.singerinfo.length > 0) {
    artist = v.singerinfo
      .map((s) => stripHtmlTags(s?.name || ''))
      .filter(Boolean)
      .join(' / ');
    if (v.singerinfo[0]?.id && String(v.singerinfo[0].id) !== '0') {
      firstArtistId = String(v.singerinfo[0].id);
    }
  } else if (v?.SingerName || v?.singername) {
    artist = stripHtmlTags(v.SingerName || v.singername).replace(/、/g, ' / ');
  } else if (Array.isArray(v?.authors) && v.authors.length > 0) {
    artist = v.authors
      .map((a) => stripHtmlTags(a?.author_name || a?.name || ''))
      .filter(Boolean)
      .join(' / ');
  }
  if (!firstArtistId && Array.isArray(v?.authors) && v.authors[0]?.author_id) {
    const aid = String(v.authors[0].author_id);
    if (aid && aid !== '0') firstArtistId = aid;
  }
  if (!firstArtistId) {
    const rawSid = v?.SingerId ?? v?.singerid;
    const candidate = Array.isArray(rawSid) ? rawSid[0] : rawSid;
    if (candidate != null && String(candidate) !== '0' && String(candidate).trim() !== '') {
      firstArtistId = String(candidate).trim();
    }
  }
  if ((!title || !artist) && rawName.includes(' - ')) {
    const idx = rawName.indexOf(' - ');
    const left = rawName.slice(0, idx).trim();
    const right = rawName.slice(idx + 3).trim();
    if (!artist) artist = left.replace(/、/g, ' / ');
    if (!title) title = right;
  }
  if (!title) title = rawName;
  if (!title) return null;

  const albumInfo = v?.albuminfo && typeof v.albuminfo === 'object' ? v.albuminfo : null;
  const rawAlbumName = stripHtmlTags(albumInfo?.name || v?.AlbumName || v?.album_name || '');
  const rawRemark = stripHtmlTags(v?.remark || '');
  const isPromoRemark = /勋章|上线|活动|主题曲|宣传/.test(rawRemark);
  const album = rawAlbumName || (isPromoRemark ? '' : rawRemark);
  const rawAlbumId = albumInfo?.id ?? v?.AlbumID ?? v?.album_id;
  const albumId =
    rawAlbumId != null && String(rawAlbumId).trim() !== '' && String(rawAlbumId) !== '0'
      ? String(rawAlbumId).trim()
      : undefined;
  const timelen = Number(v?.timelen || 0);
  const rawDur = Number(v?.Duration ?? v?.duration ?? 0);
  const durationSec = timelen > 1000 ? Math.round(timelen / 1000) : Math.round(rawDur);
  const artworkUrl = upgradeHttps(
    v?.Image ||
      v?.album_sizable_cover ||
      v?.cover ||
      v?.trans_param?.union_cover ||
      v?.sizable_cover ||
      v?.img ||
      fallbackArt ||
      ''
  );
  const mixRaw = v?.MixSongID ?? v?.mixsongid ?? v?.album_audio_id ?? v?.Audioid ?? v?.audio_id;
  const kugouAlbumAudioId =
    mixRaw != null && String(mixRaw).trim() !== '' && String(mixRaw) !== '0'
      ? String(mixRaw).trim()
      : undefined;
  const fileIdNum = Number(v?.fileid || 0);
  const kugouFileId =
    Number.isFinite(fileIdNum) && fileIdNum > 0 ? String(Math.trunc(fileIdNum)) : undefined;

  let hqHash = '';
  let sqHash = '';
  if (Array.isArray(v?.relate_goods)) {
    for (const g of v.relate_goods) {
      const lvl = Number(g?.level || 0);
      const gh = String(g?.hash || '').trim().toLowerCase();
      if (lvl === 4 && gh) hqHash = gh;
      if (lvl === 5 && gh) sqHash = gh;
    }
  }
  if (!hqHash) hqHash = String(v?.HQFileHash || v?.['320hash'] || v?.hash_high || '').trim().toLowerCase();
  if (!sqHash) sqHash = String(v?.SQFileHash || v?.sqhash || v?.hash_super || '').trim().toLowerCase();

  const traits = [];
  if (sqHash) traits.push('lossless');
  const priv = Number(v?.Privilege ?? v?.privilege ?? v?.AlbumPrivilege ?? 0);
  if (priv >= 8) traits.push('vip');

  return {
    id: `kugou:${hash}`,
    rawId: hash,
    backend: 'kugou',
    title,
    artist: artist || '未知艺人',
    artistId: firstArtistId,
    album,
    albumId,
    durationSec,
    artworkUrl,
    traits,
    kugouFileId,
    kugouHqHash: hqHash || undefined,
    kugouSqHash: sqHash || undefined,
    kugouAlbumId: albumId,
    kugouAlbumAudioId,
  };
}

/* ==================== User Library & Liked Playlist Sync ==================== */

async function fetchUserPlaylistViaPubsongs(sess, dfid, globalCollectionId, maxTracks) {
  const all = [];
  let beginIdx = 0;
  const pageSize = 100;
  let gotValid = false;
  let completedCleanly = false;
  const mid = ensureDeviceMid();

  for (let pages = 0; all.length < maxTracks && pages < 60; pages += 1) {
    const ts = Math.floor(Date.now() / 1000);
    const params = {
      dfid,
      mid,
      uuid: '-',
      appid: String(LITE_APPID),
      clientver: '11430',
      clienttime: String(ts),
      userid: sess.userid,
      token: sess.token,
      global_collection_id: globalCollectionId,
      begin_idx: String(beginIdx),
      pagesize: String(pageSize),
      plat: '1',
      type: '1',
      area_code: '1',
      module: 'CloudMusic',
    };
    params.signature = signatureAndroid(params);
    const url = buildUrl('https://gateway.kugou.com/pubsongs/v2/get_other_list_file_nofilt', params);

    let pageJson = null;
    for (const router of ['cloudlist.service.kugou.com', '', 'pubsongs.kugou.com']) {
      try {
        const headers = androidHeaders(dfid, mid, ts, router ? { 'x-router': router } : {});
        const resp = await fetch(url, { headers, signal: AbortSignal.timeout(10000) });
        if (resp.ok) {
          const json = await resp.json();
          if (Number(json?.status) === 1) {
            pageJson = json;
            break;
          }
        }
      } catch {}
    }

    if (!pageJson) {
      completedCleanly = false;
      break;
    }
    const rawSongs = pageJson?.data?.songs || pageJson?.data?.info;
    if (!Array.isArray(rawSongs)) break;
    gotValid = true;
    if (rawSongs.length === 0) {
      completedCleanly = true;
      break;
    }
    for (const item of rawSongs) {
      if (all.length >= maxTracks) break;
      const parsed = parseUserPlaylistSong(item);
      if (parsed) all.push(parsed);
    }
    if (rawSongs.length < pageSize) {
      completedCleanly = true;
      break;
    }
    beginIdx += rawSongs.length;
  }

  return gotValid ? { tracks: all, isComplete: completedCleanly && all.length < maxTracks } : null;
}

async function fetchUserPlaylistViaCloudlistV4(sess, dfid, listId, maxTracks) {
  const all = [];
  let page = 1;
  const pageSize = 100;
  let gotValid = false;
  let completedCleanly = false;
  const mid = ensureDeviceMid();

  for (let pages = 0; all.length < maxTracks && pages < 60; pages += 1) {
    const ts = Math.floor(Date.now() / 1000);
    const bodyStr = JSON.stringify({
      userid: Number(sess.userid) || 0,
      token: sess.token,
      listid: listId,
      page,
      pagesize: pageSize,
      type: 0,
      need_sort: 1,
      module: 'CloudMusic',
    });
    const params = {
      dfid,
      mid,
      uuid: '-',
      appid: String(LITE_APPID),
      clientver: '11430',
      clienttime: String(ts),
      userid: sess.userid,
      token: sess.token,
    };
    params.signature = signatureAndroid(params, bodyStr);

    let json = null;
    try {
      const resp = await fetch(buildUrl('https://gateway.kugou.com/v4/get_list_all_file', params), {
        method: 'POST',
        headers: androidHeaders(dfid, mid, ts, {
          'x-router': 'cloudlist.service.kugou.com',
          'Content-Type': 'application/json',
        }),
        body: bodyStr,
        signal: AbortSignal.timeout(10000),
      });
      if (resp.ok) {
        const parsed = await resp.json();
        if (Number(parsed?.status) === 1) json = parsed;
      }
    } catch {}

    if (!json) {
      completedCleanly = false;
      break;
    }
    const rawSongs = json?.data?.songs || json?.data?.info;
    if (!Array.isArray(rawSongs)) break;
    gotValid = true;
    if (rawSongs.length === 0) {
      completedCleanly = true;
      break;
    }
    for (const item of rawSongs) {
      if (all.length >= maxTracks) break;
      const parsed = parseUserPlaylistSong(item);
      if (parsed) all.push(parsed);
    }
    if (rawSongs.length < pageSize) {
      completedCleanly = true;
      break;
    }
    page += 1;
  }

  return gotValid ? { tracks: all, isComplete: completedCleanly && all.length < maxTracks } : null;
}

async function fetchUserPlaylistViaCloudlistLegacyGet(sess, dfid, listId, maxTracks) {
  const all = [];
  let page = 1;
  const pageSize = 100;
  let gotValid = false;
  let completedCleanly = false;
  const mid = ensureDeviceMid();

  for (let pages = 0; all.length < maxTracks && pages < 60; pages += 1) {
    const ts = Math.floor(Date.now() / 1000);
    const params = {
      dfid,
      mid,
      uuid: '-',
      appid: String(LITE_APPID),
      clientver: '11430',
      clienttime: String(ts),
      userid: sess.userid,
      token: sess.token,
      listid: String(listId),
      page: String(page),
      pagesize: String(pageSize),
      type: '0',
    };
    params.signature = signatureAndroid(params);

    let json = null;
    try {
      const resp = await fetch(buildUrl('https://gateway.kugou.com/v4/get_list_all_file', params), {
        headers: androidHeaders(dfid, mid, ts, { 'x-router': 'cloudlist.service.kugou.com' }),
        signal: AbortSignal.timeout(10000),
      });
      if (resp.ok) {
        const parsed = await resp.json();
        if (Number(parsed?.status) === 1) json = parsed;
      }
    } catch {}

    if (!json) {
      completedCleanly = false;
      break;
    }
    const rawSongs = json?.data?.songs || json?.data?.info;
    if (!Array.isArray(rawSongs)) break;
    gotValid = true;
    if (rawSongs.length === 0) {
      completedCleanly = true;
      break;
    }
    for (const item of rawSongs) {
      if (all.length >= maxTracks) break;
      const parsed = parseUserPlaylistSong(item);
      if (parsed) all.push(parsed);
    }
    if (rawSongs.length < pageSize) {
      completedCleanly = true;
      break;
    }
    page += 1;
  }

  return gotValid ? { tracks: all, isComplete: completedCleanly && all.length < maxTracks } : null;
}

export async function fetchKugouUserPlaylistTracksWithStatus(
  sess,
  { globalCollectionId = '', listId = 2, maxTracks = 5000 } = {}
) {
  if (!sess?.token || !sess?.userid) {
    const err = new Error('请先登录酷狗概念版账号');
    err.statusCode = 401;
    throw err;
  }
  const dfid = await ensureDeviceDfid(sess);

  if (globalCollectionId) {
    const pub = await fetchUserPlaylistViaPubsongs(sess, dfid, globalCollectionId, maxTracks);
    if (pub) return pub;
  }
  if (listId > 0) {
    const v4 = await fetchUserPlaylistViaCloudlistV4(sess, dfid, listId, maxTracks);
    if (v4) return v4;
    const legacy = await fetchUserPlaylistViaCloudlistLegacyGet(sess, dfid, listId, maxTracks);
    if (legacy) return legacy;
  }

  const err = new Error('读取酷狗歌单曲目失败，请重新扫码酷狗概念版后再试');
  err.statusCode = 502;
  throw err;
}

export async function fetchKugouUserLibraryOverview(sess = getKugouSessionFromSettings()) {
  if (!sess?.token || !sess?.userid) {
    const err = new Error('请先登录酷狗概念版账号');
    err.statusCode = 401;
    throw err;
  }

  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid(sess);
  const bodyStr = JSON.stringify({
    userid: Number(sess.userid) || 0,
    token: sess.token,
    total_ver: 979,
    type: 2,
    page: 1,
    pagesize: 100,
  });
  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: '11430',
    clienttime: String(ts),
    userid: sess.userid,
    token: sess.token,
  };
  params.signature = signatureAndroid(params, bodyStr);

  const resp = await fetch(buildUrl('https://gateway.kugou.com/v7/get_all_list', params), {
    method: 'POST',
    headers: androidHeaders(dfid, mid, ts, {
      'x-router': 'cloudlist.service.kugou.com',
      'Content-Type': 'application/json',
    }),
    body: bodyStr,
    signal: AbortSignal.timeout(10000),
  });
  if (!resp.ok) {
    const err = new Error('读取酷狗概念版歌单列表失败');
    err.statusCode = 502;
    throw err;
  }
  const json = await resp.json();
  const status = Number(json?.status || 0);
  const errCode = Number(json?.error_code || 0);
  if (status === 0 && (errCode === 20018 || errCode === 20001 || errCode === 401)) {
    const err = new Error('酷狗概念版登录态已过期，请重新扫码');
    err.statusCode = 401;
    throw err;
  }
  const rawList = json?.data?.info;
  if (status !== 1 || !Array.isArray(rawList)) {
    const err = new Error('读取酷狗概念版歌单列表响应异常');
    err.statusCode = 502;
    throw err;
  }

  let likedListId = 2;
  let likedListVer = 0;
  let likedGlobalCollectionId = '';
  const createdPlaylists = [];
  const collectedPlaylists = [];

  for (const item of rawList) {
    const name = stripHtmlTags(item?.name || '');
    const listid = Number(item?.listid || 0);
    const listVer = Number(item?.list_ver || 0);
    const source = Number(item?.source ?? 1);
    const type = Number(item?.type ?? 0);
    const globalId = String(item?.global_collection_id || item?.list_create_gid || '').trim();
    const count = Number(item?.count || 0);
    const pic = upgradeHttps(item?.pic || '');

    if (name === '我喜欢' || (source === 1 && type === 0 && listid === 2)) {
      likedListId = listid > 0 ? listid : 2;
      likedListVer = listVer;
      if (globalId) likedGlobalCollectionId = globalId;
      continue;
    }
    if (!name || (name === '默认收藏' && count <= 0)) continue;
    const cardId = globalId ? `gid:${globalId}` : `lid:${listid}`;
    const card = {
      id: cardId,
      kind: 'kg-user-playlist',
      backend: 'kugou',
      title: name,
      subtitle: source === 2 ? `${count} 首 · 收藏歌单` : `${count} 首 · 自建歌单`,
      description: String(item?.intro || ''),
      badge: source === 2 ? '收藏' : '自建',
      artworkUrl: pic,
      trackCount: count,
    };
    if (source === 2) collectedPlaylists.push(card);
    else createdPlaylists.push(card);
  }

  let likedTracks = [];
  let isComplete = false;
  if (likedGlobalCollectionId || likedListId > 0) {
    const res = await fetchKugouUserPlaylistTracksWithStatus(sess, {
      globalCollectionId: likedGlobalCollectionId,
      listId: likedListId,
      maxTracks: 5000,
    });
    likedTracks = res.tracks;
    isComplete = res.isComplete;
  }

  const kugouFileIdByHash = {};
  for (const t of likedTracks) {
    if (t.kugouFileId && t.rawId) {
      kugouFileIdByHash[t.rawId.toLowerCase()] = t.kugouFileId;
    }
  }

  return {
    likedListId,
    likedListVer,
    likedGlobalCollectionId,
    likedTracks,
    createdPlaylists,
    collectedPlaylists,
    kugouFileIdByHash,
    coverage: isComplete ? 'complete' : likedTracks.length >= 5000 ? 'capped' : 'partial',
  };
}

/**
 * 1:1 对齐 iOS v4.0.1 实测酷狗红心同步协议：
 * - 加歌：POST /cloudlist.service/v6/add_song（不设 x-router）
 * - 删歌：POST /v4/delete_songs（x-router: cloudlist.service.kugou.com）
 */
export async function setKugouSongFavorite(
  sess,
  { track, like, likedListId = 2, likedFileIdHint = '' } = {}
) {
  if (!sess?.token || !sess?.userid) {
    const err = new Error('请先登录酷狗概念版账号');
    err.statusCode = 401;
    throw err;
  }
  const hash = stripKugouHash(track?.rawId || track?.id);
  if (!hash) {
    const err = new Error('缺少酷狗歌曲 Hash');
    err.statusCode = 400;
    throw err;
  }

  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid(sess);
  const uidNum = Number(sess.userid) || 0;
  const filename = `${track?.artist || '未知艺人'} - ${track?.title || ''}`;
  const albumId = Number(track?.kugouAlbumId || track?.albumId || 0) || 0;
  const mixSongId = Number(track?.kugouAlbumAudioId || 0) || 0;

  if (like) {
    const ts = Math.floor(Date.now() / 1000);
    const bodyStr = JSON.stringify({
      userid: uidNum,
      token: sess.token,
      listid: likedListId > 0 ? likedListId : 2,
      list_ver: 0,
      type: 0,
      slow_upload: 1,
      scene: 'false;null',
      data: [
        {
          number: 1,
          name: filename,
          hash,
          size: 0,
          sort: 0,
          timelen: 0,
          bitrate: 0,
          album_id: albumId,
          mixsongid: mixSongId,
        },
      ],
    });
    const params = {
      dfid,
      mid,
      uuid: '-',
      appid: String(LITE_APPID),
      clientver: '11430',
      clienttime: String(ts),
      last_time: String(ts),
      last_area: 'gztx',
      userid: sess.userid,
      token: sess.token,
    };
    params.signature = signatureAndroid(params, bodyStr);

    // 路径已含 /cloudlist.service/，严格不重复加 x-router
    const resp = await fetch(buildUrl('https://gateway.kugou.com/cloudlist.service/v6/add_song', params), {
      method: 'POST',
      headers: androidHeaders(dfid, mid, ts, { 'Content-Type': 'application/json' }),
      body: bodyStr,
      signal: AbortSignal.timeout(10000),
    });
    if (!resp.ok) {
      const err = new Error('酷狗概念版网关无响应');
      err.statusCode = 502;
      throw err;
    }
    const json = await resp.json();
    const st = Number(json?.status || 0);
    const ec = Number(json?.error_code || 0);
    if (st === 1 && ec === 0) {
      let createdFileId = '';
      const infoArr = json?.data?.info || json?.data?.data || (Array.isArray(json?.data) ? json.data : []);
      if (Array.isArray(infoArr) && infoArr[0]?.fileid != null) {
        const fid = Number(infoArr[0].fileid);
        if (Number.isFinite(fid) && fid > 0) createdFileId = String(Math.trunc(fid));
      }
      return { ok: true, fileId: createdFileId || undefined };
    }
    if (ec === 20018 || ec === 20001 || ec === 401) {
      const err = new Error('酷狗概念版登录态失效，请重新扫码');
      err.statusCode = 401;
      throw err;
    }
    const err = new Error(json?.error || json?.errmsg || `酷狗概念版同步喜欢失败 (status ${st}, code ${ec})`);
    err.statusCode = ec || 500;
    throw err;
  }

  const fileId = Number(likedFileIdHint || track?.kugouFileId || 0);
  if (!Number.isFinite(fileId) || fileId <= 0) {
    const err = new Error('酷狗喜欢列表中未找到该曲目 fileid');
    err.statusCode = 400;
    throw err;
  }
  const ts = Math.floor(Date.now() / 1000);
  const bodyStr = JSON.stringify({
    listid: likedListId > 0 ? likedListId : 2,
    userid: uidNum,
    data: [{ fileid: Math.trunc(fileId) }],
    type: 0,
    token: sess.token,
    list_ver: 0,
  });
  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: '11430',
    clienttime: String(ts),
    userid: sess.userid,
    token: sess.token,
  };
  params.signature = signatureAndroid(params, bodyStr);

  const resp = await fetch(buildUrl('https://gateway.kugou.com/v4/delete_songs', params), {
    method: 'POST',
    headers: androidHeaders(dfid, mid, ts, {
      'x-router': 'cloudlist.service.kugou.com',
      'Content-Type': 'application/json',
    }),
    body: bodyStr,
    signal: AbortSignal.timeout(10000),
  });
  if (!resp.ok) {
    const err = new Error('酷狗概念版网关无响应');
    err.statusCode = 502;
    throw err;
  }
  const json = await resp.json();
  const st = Number(json?.status || 0);
  const ec = Number(json?.error_code || 0);
  if (st === 1 && ec === 0) {
    return { ok: true };
  }
  if (ec === 20018 || ec === 20001 || ec === 401) {
    const err = new Error('酷狗概念版登录态失效，请重新扫码');
    err.statusCode = 401;
    throw err;
  }
  const err = new Error(json?.error || json?.errmsg || `酷狗概念版取消喜欢失败 (status ${st}, code ${ec})`);
  err.statusCode = ec || 500;
  throw err;
}

/* ==================== Kugou Playlist Detail & Audio Stream ==================== */

async function requestMobileCdnGateway(path, extraParams = {}) {
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid();
  const params = {
    ...extraParams,
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: String(LITE_CLIENTVER),
    clienttime: String(ts),
  };
  params.signature = signatureAndroid(params);
  try {
    const resp = await fetch(buildUrl(`https://gateway.kugou.com${path}`, params), {
      headers: androidHeaders(dfid, mid, ts, { 'x-router': 'mobilecdn.kugou.com' }),
      signal: AbortSignal.timeout(10000),
    });
    if (!resp.ok) return null;
    return await resp.json();
  } catch {
    return null;
  }
}

async function fetchKugouRankSongs(rankId, limit = 60) {
  const gwJson = await requestMobileCdnGateway('/api/v3/rank/song', {
    ranktype: '1',
    plat: '0',
    pagesize: String(limit),
    area_code: '1',
    page: '1',
    rankid: String(rankId),
    with_res_tag: '0',
    version: '9108',
  });
  const gwList = gwJson?.data?.info;
  if (Array.isArray(gwList) && gwList.length > 0) {
    const parsed = gwList.map((s) => parseUserPlaylistSong(s)).filter(Boolean);
    if (parsed.length > 0) return parsed;
  }

  try {
    const resp = await fetch(
      `https://m.kugou.com/rank/info/?rankid=${encodeURIComponent(rankId)}&page=1&json=true`,
      {
        headers: {
          'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15',
        },
        signal: AbortSignal.timeout(8000),
      }
    );
    if (resp.ok) {
      const json = await resp.json();
      const list = json?.songs?.list;
      if (Array.isArray(list)) {
        return list.map((s) => parseUserPlaylistSong(s)).filter(Boolean);
      }
    }
  } catch {}
  return [];
}

export async function fetchKugouDetail(kind, id, titleHint = '', sess = getKugouSessionFromSettings()) {
  const rawId = String(id || '').trim();
  if (!rawId) throw new Error('缺少酷狗榜单或歌单 ID');

  if (kind === 'kg-user-playlist') {
    const globalCollectionId = rawId.startsWith('gid:') ? rawId.slice(4) : '';
    const listId = rawId.startsWith('lid:') ? Number(rawId.slice(4)) || 2 : 0;
    const { tracks } = await fetchKugouUserPlaylistTracksWithStatus(sess, {
      globalCollectionId,
      listId,
      maxTracks: 5000,
    });
    return {
      id: rawId,
      kind: 'kg-user-playlist',
      backend: 'kugou',
      title: titleHint || '酷狗歌单',
      subtitle: `酷狗概念版 · ${tracks.length} 首歌曲`,
      description: '',
      artworkUrl: tracks.find((t) => t.artworkUrl)?.artworkUrl || '',
      tracks,
    };
  }

  if (kind === 'kg-toplist' || kind === 'kugou-toplist') {
    const tracks = await fetchKugouRankSongs(rawId, 60);
    return {
      id: rawId,
      kind: 'kg-toplist',
      backend: 'kugou',
      title: titleHint || '酷狗官方榜',
      subtitle: `酷狗官方排行榜 · ${tracks.length} 首歌曲`,
      description: '',
      artworkUrl: tracks.find((t) => t.artworkUrl)?.artworkUrl || '',
      tracks,
    };
  }

  if (kind === 'kg-playlist' || kind === 'kugou-playlist') {
    const [metaJson, gwJson] = await Promise.all([
      (async () => {
        try {
          const resp = await fetch(`https://m.kugou.com/plist/list/${encodeURIComponent(rawId)}?json=true`, {
            headers: {
              'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15',
            },
            signal: AbortSignal.timeout(8000),
          });
          return resp.ok ? await resp.json() : null;
        } catch {
          return null;
        }
      })(),
      requestMobileCdnGateway('/api/v3/special/song', {
        specialid: rawId,
        page: '1',
        pagesize: '80',
        plat: '0',
        version: '9108',
      }),
    ]);

    const info = metaJson?.info?.list || {};
    const title = stripHtmlTags(info.specialname || '') || titleHint || '酷狗歌单';
    const creator = stripHtmlTags(info.nickname || info.username || '');
    const description = stripHtmlTags(info.intro || '');
    const cover = upgradeHttps(info.imgurl || '');
    const rawSongs =
      (Array.isArray(gwJson?.data?.info) && gwJson.data.info.length > 0 ? gwJson.data.info : null) ||
      (Array.isArray(metaJson?.list?.list?.info) ? metaJson.list.list.info : []);
    const tracks = rawSongs.map((s) => parseUserPlaylistSong(s, cover)).filter(Boolean);
    const artworkUrl = cover || tracks.find((t) => t.artworkUrl)?.artworkUrl || '';
    return {
      id: rawId,
      kind: 'kg-playlist',
      backend: 'kugou',
      title,
      subtitle: creator ? `by ${creator} · ${tracks.length} 首歌曲` : `酷狗精选歌单 · ${tracks.length} 首歌曲`,
      description,
      artworkUrl,
      tracks,
    };
  }

  throw new Error(`暂不支持的酷狗详情类型: ${kind}`);
}

async function requestV5Url(
  sess,
  { hash, qualityParam, albumId = 0, albumAudioId = 0, freePart = false, defaultExt, label, kbps, expectedDurationSec = 0 }
) {
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid(sess);
  const uidStr = sess?.userid || '0';

  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: '11430',
    clienttime: String(ts),
    album_id: String(albumId || 0),
    area_code: '1',
    hash,
    ssa_flag: 'is_fromtrack',
    version: '11430',
    page_id: '967177915',
    quality: qualityParam,
    album_audio_id: String(albumAudioId || 0),
    behavior: 'play',
    pid: '411',
    cmd: '26',
    pidversion: '3001',
    IsFreePart: freePart ? '1' : '0',
    ppage_id: '356753938,823673182,967485191',
    cdnBackup: '1',
    module: '',
  };
  if (sess?.token && sess?.userid) {
    params.token = sess.token;
    params.userid = sess.userid;
  }
  params.key = signKey(hash, mid, uidStr);
  params.signature = signatureAndroid(params);

  try {
    const resp = await fetch(buildUrl('https://gateway.kugou.com/v5/url', params), {
      headers: androidHeaders(dfid, mid, ts, { 'x-router': 'trackercdn.kugou.com' }),
      signal: AbortSignal.timeout(10000),
    });
    if (!resp.ok) return null;
    const json = await resp.json();
    const primary = Array.isArray(json?.url) ? json.url : [];
    const backup = Array.isArray(json?.backupUrl) ? json.backupUrl : [];
    const seen = new Set();
    const validUrls = [...primary, ...backup]
      .map((u) => String(u || '').trim())
      .filter((u) => {
        if (!u || seen.has(u)) return false;
        seen.add(u);
        const lower = u.toLowerCase();
        return !lower.includes('.kgm') && !lower.includes('.vpr') && !lower.includes('.ogg') && !lower.includes('.ape');
      });
    if (!validUrls.length) return null;
    const ext = String(json?.extName || defaultExt || 'mp3').toLowerCase();
    if (UNPLAYABLE_EXTS.has(ext)) return null;
    const nestedOffset = json?.trans_param?.hash_offset;
    const hasNestedOffset = Boolean(
      nestedOffset && (Number(nestedOffset.end_ms) > 0 || Number(nestedOffset.end_byte) > 0 || nestedOffset.clip_hash)
    );
    const returnedSec = Number(json?.timeLength || 0);
    const isShortClip =
      expectedDurationSec > 90 &&
      returnedSec > 0 &&
      returnedSec <= 65 &&
      returnedSec < expectedDurationSec * 0.55;
    const isTrial =
      freePart ||
      isShortClip ||
      (json?.hash_offset != null && Number(json?.priv_status) === 0) ||
      (hasNestedOffset && (Number(json?.priv_status) === 0 || Boolean(nestedOffset?.clip_hash)));
    return {
      url: validUrls[0],
      backupUrls: validUrls.slice(1),
      referer: 'https://www.kugou.com/',
      cookie: '',
      ext,
      qualityLabel: isTrial ? '概念版 试听' : `酷狗 ${label}`,
      bitrateKbps: kbps,
      isTrial,
    };
  } catch {
    return null;
  }
}

export async function resolveKugouStream(rawHash, opts = {}, quality = 'flac', sess = getKugouSessionFromSettings()) {
  const stdHash = stripKugouHash(rawHash);
  if (!stdHash) throw new Error('无效的酷狗歌曲 Hash');

  const hqHash = stripKugouHash(opts.hqHash || '');
  const sqHash = stripKugouHash(opts.sqHash || '');
  const albumId = Number(opts.albumId || 0) || 0;
  const albumAudioId = Number(opts.albumAudioId || 0) || 0;
  const expectedDurationSec = Number(opts.durationSec || 0) || 0;
  await ensureDeviceDfid(sess);

  const candidates = [];
  if (quality === 'flac') {
    if (sqHash) candidates.push({ qualityParam: 'flac', hash: sqHash, ext: 'flac', label: '无损 FLAC', kbps: 900 });
    if (hqHash) candidates.push({ qualityParam: '320', hash: hqHash, ext: 'mp3', label: 'HQ 320k', kbps: 320 });
    candidates.push({ qualityParam: '128', hash: stdHash, ext: 'mp3', label: '标准 128k', kbps: 128 });
  } else if (quality === 'mp3_320') {
    if (hqHash) candidates.push({ qualityParam: '320', hash: hqHash, ext: 'mp3', label: 'HQ 320k', kbps: 320 });
    candidates.push({ qualityParam: '128', hash: stdHash, ext: 'mp3', label: '标准 128k', kbps: 128 });
  } else {
    candidates.push({ qualityParam: '128', hash: stdHash, ext: 'mp3', label: '标准 128k', kbps: 128 });
  }

  for (const c of candidates) {
    const stream = await requestV5Url(sess, {
      ...c,
      albumId,
      albumAudioId,
      freePart: false,
      defaultExt: c.ext,
      expectedDurationSec,
    });
    if (stream) return stream;
  }

  const trial = await requestV5Url(sess, {
    hash: stdHash,
    qualityParam: '128',
    albumId,
    albumAudioId,
    freePart: true,
    defaultExt: 'mp3',
    label: '概念版 试听',
    kbps: 128,
    expectedDurationSec,
  });
  if (trial) return trial;
  throw new Error('该曲目在酷狗需要概念版 VIP 或暂不可播（可在设置中扫码登录酷狗概念版）');
}

/* ==================== Search Catalog (1:1 iOS NativeKugouService) ==================== */

async function searchKugouSongsGateway(query, sess, limit = 20) {
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid(sess);
  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: '201',
    clienttime: String(ts),
    keyword: query,
    page: '1',
    pagesize: String(limit),
    platform: 'AndroidFilter',
    iscorrection: '1',
    privilegefilter: '0',
    area_code: '1',
    dopicfull: '1',
  };
  if (sess?.token && sess?.userid) {
    params.token = sess.token;
    params.userid = sess.userid;
  }
  params.signature = signatureAndroid(params);

  try {
    const resp = await fetch(buildUrl('https://gateway.kugou.com/v2/search/song', params), {
      headers: androidHeaders(dfid, mid, ts, { 'x-router': 'complexsearch.kugou.com' }),
      signal: AbortSignal.timeout(8000),
    });
    if (!resp.ok) return [];
    const json = await resp.json();
    const lists = json?.data?.lists;
    return Array.isArray(lists) ? lists.map((v) => parseUserPlaylistSong(v)).filter(Boolean) : [];
  } catch {
    return [];
  }
}

async function searchKugouPlaylistsGateway(query, sess, limit = 10) {
  const ts = Math.floor(Date.now() / 1000);
  const mid = ensureDeviceMid();
  const dfid = await ensureDeviceDfid(sess);
  const params = {
    dfid,
    mid,
    uuid: '-',
    appid: String(LITE_APPID),
    clientver: String(LITE_CLIENTVER),
    clienttime: String(ts),
    keyword: query,
    page: '1',
    pagesize: String(limit),
    platform: 'AndroidFilter',
    iscorrection: '1',
    area_code: '1',
  };
  if (sess?.token && sess?.userid) {
    params.token = sess.token;
    params.userid = sess.userid;
  }
  params.signature = signatureAndroid(params);

  try {
    const resp = await fetch(buildUrl('https://gateway.kugou.com/v1/search/special', params), {
      headers: androidHeaders(dfid, mid, ts, { 'x-router': 'complexsearch.kugou.com' }),
      signal: AbortSignal.timeout(7500),
    });
    if (!resp.ok) return [];
    const json = await resp.json();
    const lists = json?.data?.lists || json?.data?.info || [];
    const seen = new Set();
    return lists
      .map((item) => {
        const id = item?.specialid != null ? String(item.specialid).trim() : '';
        const title = stripHtmlTags(item?.specialname || '');
        if (!id || id === '0' || !title || seen.has(id)) return null;
        seen.add(id);
        const nick = stripHtmlTags(item?.nickname || item?.username || '');
        const count = Number(item?.song_count ?? item?.songcount ?? 0) || undefined;
        return {
          id,
          kind: 'kg-playlist',
          backend: 'kugou',
          title,
          subtitle: nick ? `by ${nick}` : '酷狗歌单',
          badge: '酷狗歌单',
          artworkUrl: upgradeHttps(item?.imgurl || item?.img || ''),
          trackCount: count,
        };
      })
      .filter(Boolean);
  } catch {
    return [];
  }
}

async function searchKugouSongsPublic(query, limit = 20) {
  const q = String(query || '').trim();
  if (!q) return [];
  try {
    const url = `https://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=${encodeURIComponent(q)}&page=1&pagesize=${limit}&showtype=1`;
    const resp = await fetch(url, {
      headers: { 'User-Agent': DEFAULT_UA },
      signal: AbortSignal.timeout(8000),
    });
    if (!resp.ok) return [];
    const json = await resp.json();
    const list = json?.data?.info;
    return Array.isArray(list) ? list.map((v) => parseUserPlaylistSong(v)).filter(Boolean) : [];
  } catch {
    return [];
  }
}

export async function searchKugouCatalog(query, sess = getKugouSessionFromSettings(), limit = 20) {
  const q = String(query || '').trim();
  if (!q) return { songs: [], playlists: [], albums: [], artists: [] };

  const [gwSongs, playlists] = await Promise.all([
    searchKugouSongsGateway(q, sess, limit),
    searchKugouPlaylistsGateway(q, sess, 10),
  ]);
  const songs = gwSongs.length > 0 ? gwSongs : await searchKugouSongsPublic(q, limit);

  // Derive unique albums & artists from matched Kugou songs so users can jump straight to Album/Artist pages
  const seenAlb = new Set();
  const albums = [];
  const seenArt = new Set();
  const artists = [];
  for (const s of songs) {
    if (s.albumId && s.album && !seenAlb.has(s.albumId) && albums.length < 10) {
      seenAlb.add(s.albumId);
      albums.push({
        id: s.albumId,
        kind: 'kg-album',
        backend: 'kugou',
        title: s.album,
        subtitle: s.artist || '酷狗专辑',
        badge: '专辑',
        artworkUrl: s.artworkUrl || '',
        artistId: s.artistId,
      });
    }
    if (s.artistId && s.artist && !seenArt.has(s.artistId) && artists.length < 6) {
      const primaryName = s.artist.split(/\s*[\/、]\s*/)[0]?.trim() || s.artist;
      seenArt.add(s.artistId);
      artists.push({
        id: s.artistId,
        kind: 'kg-artist',
        backend: 'kugou',
        title: primaryName,
        subtitle: '酷狗艺人',
        badge: '艺人',
        artworkUrl: s.artworkUrl || '',
      });
    }
  }

  return { songs, playlists, albums, artists };
}

/* ==================== Immersive Artist & Album Profiles (1:1 iOS v4.0.1) ==================== */

async function searchKugouSongsBest(query, limit = 20) {
  const q = String(query || '').trim();
  if (!q) return [];
  const gwSongs = await searchKugouSongsGateway(q, getKugouSessionFromSettings(), limit);
  if (gwSongs.length > 0) return gwSongs;
  return searchKugouSongsPublic(q, limit);
}

export async function fetchKugouArtistProfile(id, nameHint = '') {
  let resolvedId = String(id || '').trim().replace(/^kg-artist:|^kugou:/i, '');
  const cleanName = String(nameHint || '').trim();
  if ((!resolvedId || resolvedId === '0') && cleanName) {
    const songs = await searchKugouSongsBest(cleanName, 12);
    const normQ = normalizeMatchToken(cleanName);
    const hit =
      songs.find((s) => {
        if (!s.artistId) return false;
        const normArtist = normalizeMatchToken(s.artist);
        return normQ && (normArtist === normQ || normArtist.includes(normQ));
      }) || songs.find((s) => s.artistId);
    if (hit?.artistId) resolvedId = hit.artistId;
  }

  let topSongs = [];
  let albums = [];
  let heroArt = '';
  let biography = null;
  let resolvedName = cleanName || '酷狗艺人';

  if (resolvedId && resolvedId !== '0') {
    const [infoJson, songsJson, albumsJson] = await Promise.all([
      requestMobileCdnGateway('/api/v3/singer/info', { singerid: resolvedId }),
      requestMobileCdnGateway('/api/v3/singer/song', {
        singerid: resolvedId,
        page: '1',
        pagesize: '50',
        sorttype: '2',
        plat: '0',
        version: '9108',
      }),
      requestMobileCdnGateway('/api/v3/singer/album', {
        singerid: resolvedId,
        page: '1',
        pagesize: '40',
        plat: '0',
        version: '9108',
      }),
    ]);

    const infoData = infoJson?.data || {};
    if (infoData.singername) resolvedName = stripHtmlTags(infoData.singername);
    if (infoData.imgurl) heroArt = upgradeHttps(infoData.imgurl);
    const intro = cleanEditorialText(infoData.intro || '');
    if (intro) biography = intro;

    topSongs = (songsJson?.data?.info || [])
      .map((s) => parseUserPlaylistSong(s, heroArt))
      .filter(Boolean);

    albums = (albumsJson?.data?.info || [])
      .map((item) => {
        const aid = item?.albumid ? String(item.albumid) : '';
        const title = stripHtmlTags(item?.albumname || '');
        if (!aid || aid === '0' || !title) return null;
        const pub = String(item?.publishtime || '').trim();
        return {
          id: aid,
          kind: 'kg-album',
          backend: 'kugou',
          title,
          subtitle: resolvedName,
          description: cleanEditorialText(item?.intro || '') || undefined,
          badge: '专辑',
          artworkUrl: upgradeHttps(item?.imgurl || ''),
          trackCount: Number(item?.songcount || 0) || undefined,
          releaseDate: formatChineseDate(pub) || undefined,
          releaseYear: pub.length >= 4 ? pub.slice(0, 4) : undefined,
          artistId: resolvedId,
        };
      })
      .filter(Boolean);
  }

  if (topSongs.length === 0 && cleanName) {
    topSongs = await searchKugouSongsBest(cleanName, 30);
  }
  if (topSongs.length === 0 && albums.length === 0 && !biography) {
    throw new Error('加载酷狗艺人资料失败，请稍后重试');
  }

  const classified = classifyArtistReleases(albums);
  const finalHero = heroArt || classified.latestRelease?.artworkUrl || topSongs[0]?.artworkUrl || '';

  return {
    id: resolvedId || cleanName,
    backend: 'kugou',
    name: resolvedName,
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

export async function fetchKugouAlbumProfile(id, titleHint = '', artistHint = '') {
  let resolvedId = String(id || '').trim().replace(/^kg-album:|^kugou:/i, '');
  const cleanTitle = String(titleHint || '').trim();
  const cleanArtist = String(artistHint || '').trim();
  if (!resolvedId || resolvedId === '0') {
    const queries = [
      `${cleanTitle} ${cleanArtist}`.trim(),
      cleanTitle,
    ].filter((q, idx, arr) => Boolean(q) && arr.indexOf(q) === idx);
    const normArtist = normalizeMatchToken(cleanArtist);
    const normTitle = normalizeMatchToken(cleanTitle);
    for (const q of queries) {
      const songs = await searchKugouSongsBest(q, 12);
      const hit =
        songs.find((s) => {
          const aid = s.kugouAlbumId || s.albumId;
          if (!aid || aid === '0') return false;
          const sa = normalizeMatchToken(s.artist);
          const st = normalizeMatchToken(s.album);
          const artistOk = !normArtist || sa.includes(normArtist) || normArtist.includes(sa);
          const titleOk = !normTitle || !st || st.includes(normTitle) || normTitle.includes(st);
          return artistOk && titleOk;
        }) || songs.find((s) => (s.kugouAlbumId || s.albumId) && (s.kugouAlbumId || s.albumId) !== '0');
      if (hit) {
        resolvedId = String(hit.kugouAlbumId || hit.albumId);
        break;
      }
    }
  }
  if (!resolvedId || resolvedId === '0') {
    throw new Error('未找到该酷狗专辑信息');
  }

  const [infoJson, songsJson] = await Promise.all([
    requestMobileCdnGateway('/api/v3/album/info', { albumid: resolvedId }),
    requestMobileCdnGateway('/api/v3/album/song', {
      albumid: resolvedId,
      page: '1',
      pagesize: '100',
      plat: '0',
      version: '9108',
    }),
  ]);
  if (!infoJson && !songsJson) {
    throw new Error('加载酷狗专辑资料失败，请稍后重试');
  }

  const infoData = infoJson?.data || {};
  const art = upgradeHttps(infoData.imgurl || '');
  const tracks = (songsJson?.data?.info || [])
    .map((s) => parseUserPlaylistSong(s, art))
    .filter(Boolean);
  const title = stripHtmlTags(infoData.albumname || '') || cleanTitle || '酷狗专辑';
  const artist = stripHtmlTags(infoData.singername || '') || cleanArtist || '酷狗艺人';
  const artistId = infoData.singerid ? String(infoData.singerid) : undefined;
  const pub = String(infoData.publishtime || '').trim();
  const releaseYear = pub.length >= 4 ? pub.slice(0, 4) : null;
  const releaseDate = formatChineseDate(pub);
  const editorialNotes = cleanEditorialText(infoData.intro || '') || null;
  const company = stripHtmlTags(infoData.company || '') || null;
  const isLossless = tracks.some((t) => (t.traits || []).includes('lossless'));

  return {
    id: resolvedId,
    backend: 'kugou',
    title,
    artist,
    artistId,
    artworkUrl: art || tracks[0]?.artworkUrl || '',
    genre: null,
    releaseYear,
    releaseDate,
    recordLabel: company,
    copyright: company ? `℗ ${releaseYear || ''} ${company}`.trim() : null,
    editorialNotes,
    isLossless,
    isHiRes: false,
    trackCount: Math.max(tracks.length, Number(infoData.songcount || 0)),
    tracks,
  };
}
