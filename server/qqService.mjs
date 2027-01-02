import crypto from 'node:crypto';
import {
  classifyArtistReleases,
  cleanEditorialText,
  formatChineseDate,
  isReliableArtistNameMatch,
  normalizeMatchToken,
} from './catalogProfileHelpers.mjs';
import { toSimplifiedChinese } from './providers/tcrrryMatch.mjs';

const QQ_REFERER = 'https://y.qq.com/';
const QQ_MUSICU_URL = 'https://u.y.qq.com/cgi-bin/musicu.fcg';
const QQ_PUBLIC_SEARCH_HOSTS = ['shc6.y.qq.com', 'shc.y.qq.com'];
const QQ_PLACEHOLDER_ALBUM_MID = '00000000000000';
const DEFAULT_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

const qqQrSessions = new Map();

export function stripQqId(raw) {
  return String(raw || '')
    .trim()
    .replace(/^qq-song:|^qq:/i, '');
}

export function parseQqCookieFields(rawCookie) {
  let cleanedRaw = String(rawCookie || '')
    .replace(/[\r\n]+/g, '; ')
    .trim()
    .replace(/^cookie:\s*/i, '')
    .replace(/^['"]|['"]$/g, '');
  let uin = '';
  let keyst = '';
  let tmeLoginType = '';
  let euin = '';
  let openid = '';
  let unionid = '';
  let foundWxUin = false;
  for (const seg of cleanedRaw.split(';')) {
    const eq = seg.indexOf('=');
    if (eq <= 0) continue;
    const key = seg.slice(0, eq).trim().toLowerCase();
    const rawVal = seg.slice(eq + 1).trim();
    if (key === 'musicid' || key === 'uin' || key === 'p_uin' || key === 'wxuin' || key === 'qqmusic_uin' || key === 'o_cookie') {
      const cleaned = rawVal.replace(/^o+/i, '').replace(/^0+/, '');
      if (cleaned && /^\d+$/.test(cleaned) && (!uin || key === 'musicid' || key === 'wxuin')) {
        uin = cleaned;
        if (key === 'wxuin') foundWxUin = true;
      }
    } else if ((key === 'qm_keyst' || key === 'qqmusic_key' || key === 'musickey' || key === 'music_key') && rawVal) {
      keyst = rawVal;
    } else if (key === 'tmelogintype' && rawVal) {
      tmeLoginType = rawVal;
    } else if ((key === 'euin' || key === 'encrypt_uin') && rawVal) {
      euin = rawVal;
    } else if ((key === 'wxopenid' || key === 'openid') && rawVal) {
      openid = rawVal;
    } else if ((key === 'wxunionid' || key === 'unionid') && rawVal) {
      unionid = rawVal;
    }
  }
  if (!tmeLoginType && keyst) {
    tmeLoginType = keyst.startsWith('W_X_') || foundWxUin ? '1' : '2';
  }
  return { uin, keyst, tmeLoginType, euin, openid, unionid };
}

function upgradeHttps(url) {
  const u = String(url || '').trim();
  if (!u || u.includes(QQ_PLACEHOLDER_ALBUM_MID)) return '';
  if (u.startsWith('http://')) return `https://${u.slice(7)}`;
  if (u.startsWith('//')) return `https:${u}`;
  return u;
}

function qqAlbumCover(albumMid) {
  const m = String(albumMid || '').trim();
  if (!m || m === QQ_PLACEHOLDER_ALBUM_MID) return '';
  return `https://y.gtimg.cn/music/photo_new/T002R500x500M000${m}.jpg`;
}

function decodeHtmlEntities(s) {
  return String(s || '')
    .replace(/&apos;|&#39;/g, "'")
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>');
}

function parseQqSong(v, fallbackArt = '') {
  const mid = String(v?.mid || v?.songmid || '').trim();
  const title = decodeHtmlEntities(v?.name || v?.title || v?.songname || '').trim();
  if (!mid || !title) return null;

  const singers = Array.isArray(v?.singer) ? v.singer : [];
  const artist = singers
    .map((s) => decodeHtmlEntities(s?.name || s?.title || '').trim())
    .filter(Boolean)
    .join(' / ');
  const firstArtistId = singers[0]?.mid ? String(singers[0].mid).trim() : undefined;

  const album = decodeHtmlEntities(v?.album?.name || v?.album?.title || v?.albumname || '').trim();
  const albumMid = String(v?.album?.mid || v?.album?.pmid || v?.albummid || v?.albumpmid || '').trim();
  const discRaw = Number(v?.index_cd ?? 0);
  const discNumber = Number.isFinite(discRaw) && discRaw >= 0 && v?.index_cd != null ? discRaw + 1 : undefined;
  const trackRaw = Number(v?.index_album ?? 0);
  const trackNumber = Number.isFinite(trackRaw) && trackRaw > 0 ? Math.trunc(trackRaw) : undefined;
  const artworkUrl = qqAlbumCover(albumMid) || upgradeHttps(fallbackArt);
  const mediaMid = String(v?.file?.media_mid || v?.strMediaMid || mid).trim() || mid;
  const numericSongId = v?.id || v?.songid ? String(v.id || v.songid) : '';
  const durationSec = Math.round(Number(v?.interval || 0));

  const traits = [];
  if (Number(v?.file?.size_hires || 0) > 0) traits.push('hi-res');
  else if (Number(v?.file?.size_flac || v?.sizeflac || 0) > 0) traits.push('lossless');
  if (Number(v?.pay?.pay_play || 0) === 1) traits.push('vip');

  return {
    id: `qq:${mid}`,
    rawId: mid,
    mediaMid,
    qqSongId: numericSongId,
    backend: 'qq',
    title,
    artist: artist || '未知艺人',
    artistId: firstArtistId || undefined,
    album,
    albumId: albumMid && albumMid !== QQ_PLACEHOLDER_ALBUM_MID ? albumMid : undefined,
    discNumber,
    trackNumber,
    durationSec,
    artworkUrl,
    traits,
  };
}

function parseQqJsonSafe(text) {
  return JSON.parse(text, (_key, value, ctx) => {
    if (typeof value === 'number' && ctx?.source && /^\d{16,}$/.test(ctx.source)) {
      return ctx.source;
    }
    return value;
  });
}

function rawJsonUint(idStr) {
  const clean = String(idStr || '').trim();
  if (!/^\d+$/.test(clean)) return 0;
  if (typeof JSON.rawJSON === 'function') {
    return JSON.rawJSON(clean);
  }
  return Number(clean);
}

async function qqMusicu(bodyObj, cookie = '', timeoutMs = 10000, webMode = false) {
  const { uin, keyst, tmeLoginType } = parseQqCookieFields(cookie);
  const comm = webMode
    ? {
        ct: 24,
        cv: 0,
        format: 'json',
        platform: 'yqq',
        tmeAppID: 'qqmusic',
        g_tk: keyst ? calcGtk(keyst) : 5381,
        ...(uin ? { uin } : {}),
        ...(keyst ? { authst: keyst } : {}),
        ...(tmeLoginType ? { tmeLoginType } : {}),
      }
    : {
        ct: 11,
        cv: 13050008,
        v: 13050008,
        os_ver: '12',
        phonetype: '0',
        devicelevel: '31',
        tmeAppID: 'qqmusic',
        g_tk: keyst ? calcGtk(keyst) : 5381,
        ...(uin ? { uin } : {}),
        ...(keyst ? { authst: keyst } : {}),
        ...(tmeLoginType ? { tmeLoginType } : {}),
      };
  const headers = {
    'User-Agent': DEFAULT_UA,
    Referer: QQ_REFERER,
    Origin: 'https://y.qq.com',
    'Content-Type': 'application/json',
    ...(String(cookie || '').trim() ? { Cookie: String(cookie).trim() } : {}),
  };
  const resp = await fetch(QQ_MUSICU_URL, {
    method: 'POST',
    headers,
    body: JSON.stringify({ ...bodyObj, comm }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!resp.ok) throw new Error(`QQ 音乐接口 HTTP ${resp.status}`);
  return parseQqJsonSafe(await resp.text());
}

/* ==================== QQ / WeChat QR Code Login ==================== */

function cleanupQqQrSessions() {
  const now = Date.now();
  for (const [k, s] of qqQrSessions.entries()) {
    if (now - s.createdAt > 5 * 60 * 1000) qqQrSessions.delete(k);
  }
}

function calcPtQrToken(qrsig) {
  let e = 0;
  for (let i = 0; i < qrsig.length; i++) {
    e += (e << 5) + qrsig.charCodeAt(i);
  }
  return 2147483647 & e;
}

function calcGtk(skey) {
  let hash = 5381;
  for (let i = 0; i < skey.length; i++) {
    hash += (hash << 5) + skey.charCodeAt(i);
  }
  return hash & 0x7fffffff;
}

function extractSetCookies(headers) {
  const list = typeof headers.getSetCookie === 'function'
    ? headers.getSetCookie()
    : [headers.get('set-cookie') || ''].filter(Boolean);
  const map = new Map();
  for (const raw of list) {
    const first = String(raw || '').split(';')[0] || '';
    const eq = first.indexOf('=');
    if (eq <= 0) continue;
    const k = first.slice(0, eq).trim();
    const v = first.slice(eq + 1).trim();
    if (k && v) map.set(k, v);
  }
  return map;
}

function buildCookieFromLoginData(data, loginType, fallbackUin = '') {
  const musicid = String(data?.str_musicid || data?.musicid || data?.uin || fallbackUin || '').trim();
  const musickey = String(data?.musickey || data?.qm_keyst || data?.qqmusic_key || '').trim();
  if (!musicid || !musickey) return '';
  const parts = [
    `uin=${musicid}`,
    `musicid=${musicid}`,
    `qm_keyst=${musickey}`,
    `qqmusic_key=${musickey}`,
    `tmeLoginType=${loginType}`,
  ];
  if (data?.encryptUin) parts.push(`euin=${data.encryptUin}`);
  if (data?.openid) parts.push(`wxopenid=${data.openid}`);
  if (data?.unionid) parts.push(`wxunionid=${data.unionid}`);
  if (data?.refresh_key) parts.push(`qqmusic_refresh_key=${data.refresh_key}`);
  return parts.join('; ');
}

export async function startQqQrLogin(mode = 'qq') {
  cleanupQqQrSessions();
  const normalizedMode = mode === 'wx' ? 'wx' : 'qq';
  const key = `qqqr-${normalizedMode}-${crypto.randomBytes(8).toString('hex')}`;

  if (normalizedMode === 'wx') {
    const wxPageUrl =
      'https://open.weixin.qq.com/connect/qrconnect?appid=wx48db31d50e334801&redirect_uri=' +
      encodeURIComponent('https://y.qq.com/portal/wx_redirect.html?login_type=2&surl=https://y.qq.com/') +
      '&response_type=code&scope=snsapi_login&state=STATE&href=https://y.qq.com/mediastyle/music_v17/src/css/popup_wechat.css#wechat_redirect';
    const pageResp = await fetch(wxPageUrl, {
      headers: { 'User-Agent': DEFAULT_UA },
      signal: AbortSignal.timeout(8000),
    });
    if (!pageResp.ok) throw new Error(`微信二维码页面请求失败 HTTP ${pageResp.status}`);
    const html = await pageResp.text();
    const m = html.match(/\/connect\/qrcode\/([A-Za-z0-9_-]+)/);
    if (!m?.[1]) throw new Error('未能解析微信登录二维码标识');
    const uuid = m[1];
    const imgResp = await fetch(`https://open.weixin.qq.com/connect/qrcode/${uuid}`, {
      headers: { 'User-Agent': DEFAULT_UA, Referer: 'https://open.weixin.qq.com/' },
      signal: AbortSignal.timeout(8000),
    });
    if (!imgResp.ok) throw new Error(`拉取微信二维码图片失败 HTTP ${imgResp.status}`);
    const buf = Buffer.from(await imgResp.arrayBuffer());
    const qrDataUrl = `data:image/jpeg;base64,${buf.toString('base64')}`;

    qqQrSessions.set(key, { mode: 'wx', uuid, createdAt: Date.now() });
    return {
      key,
      mode: 'wx',
      qrDataUrl,
      message: '请使用微信扫一扫登录 QQ 音乐',
    };
  }

  // QQ App QR login via ptlogin2
  const qqUrl = `https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=${Math.random()}&daid=383&pt_3rd_aid=100497308`;
  const resp = await fetch(qqUrl, {
    headers: { 'User-Agent': DEFAULT_UA, Referer: 'https://xui.ptlogin2.qq.com/' },
    signal: AbortSignal.timeout(8000),
  });
  if (!resp.ok) throw new Error(`QQ 登录二维码请求失败 HTTP ${resp.status}`);
  const cookies = extractSetCookies(resp.headers);
  const qrsig = cookies.get('qrsig') || '';
  if (!qrsig) throw new Error('未获取到 QQ 登录 qrsig 凭证');
  const buf = Buffer.from(await resp.arrayBuffer());
  const qrDataUrl = `data:image/png;base64,${buf.toString('base64')}`;

  qqQrSessions.set(key, { mode: 'qq', qrsig, createdAt: Date.now() });
  return {
    key,
    mode: 'qq',
    qrDataUrl,
    message: '请使用手机 QQ 扫一扫登录 QQ 音乐',
  };
}

export async function pollQqQrLogin(key) {
  cleanupQqQrSessions();
  const sess = qqQrSessions.get(key);
  if (!sess) {
    return { code: 800, message: '二维码会话已失效，请重新生成', cookie: '' };
  }

  if (sess.mode === 'wx') {
    const pollUrl = `https://lp.open.weixin.qq.com/connect/l/qrconnect?uuid=${encodeURIComponent(sess.uuid)}&_=${Date.now()}`;
    let text = '';
    try {
      const resp = await fetch(pollUrl, {
        headers: { 'User-Agent': DEFAULT_UA, Referer: 'https://open.weixin.qq.com/' },
        signal: AbortSignal.timeout(3500),
      });
      text = await resp.text();
    } catch (err) {
      if (err?.name === 'TimeoutError' || err?.name === 'AbortError') {
        return { code: 801, message: '等待微信扫码…', cookie: '' };
      }
      throw err;
    }

    const codeMatch = text.match(/wx_errcode\s*=\s*(\d+)/);
    const wxCodeMatch = text.match(/wx_code\s*=\s*'([^']*)'/);
    const errCode = Number(codeMatch?.[1] || 408);
    const wxCode = String(wxCodeMatch?.[1] || '').trim();

    if (errCode === 408) return { code: 801, message: '等待微信扫码…', cookie: '' };
    if (errCode === 404) return { code: 802, message: '已扫码，请在微信点击确认登录', cookie: '' };
    if (errCode === 402 || errCode === 403 || errCode === 500) {
      qqQrSessions.delete(key);
      return { code: 800, message: '微信二维码已过期或已取消，请重新获取', cookie: '' };
    }
    if (errCode === 405 && wxCode) {
      qqQrSessions.delete(key);
      const exchResp = await fetch(QQ_MUSICU_URL, {
        method: 'POST',
        headers: {
          'User-Agent': DEFAULT_UA,
          Referer: QQ_REFERER,
          Origin: 'https://y.qq.com',
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({
          comm: { ct: 11, cv: 13050008, tmeAppID: 'qqmusic', tmeLoginType: '1' },
          req: {
            module: 'music.login.LoginServer',
            method: 'Login',
            param: { code: wxCode, strAppid: 'wx48db31d50e334801' },
          },
        }),
        signal: AbortSignal.timeout(10000),
      });
      const exchJson = parseQqJsonSafe(await exchResp.text());
      const loginData = exchJson?.req?.data || {};
      const cookie = buildCookieFromLoginData(loginData, '1');
      if (!cookie) {
        return {
          code: 800,
          message: `微信授权成功，但换取 QQ 音乐凭证失败（code=${exchJson?.req?.code ?? 'unknown'}）`,
          cookie: '',
        };
      }
      return { code: 803, message: '微信扫码登录成功！', cookie };
    }
    return { code: 801, message: '等待微信扫码…', cookie: '' };
  }

  // QQ App QR poll
  const ptqrtoken = calcPtQrToken(sess.qrsig);
  const pollUrl =
    'https://ssl.ptlogin2.qq.com/ptqrlogin?' +
    new URLSearchParams({
      u1: 'https://graph.qq.com/oauth2.0/login_jump',
      ptqrtoken: String(ptqrtoken),
      ptredirect: '0',
      h: '1',
      t: '1',
      g: '1',
      from_ui: '1',
      ptlang: '2052',
      action: `0-0-${Date.now()}`,
      js_ver: '20102616',
      js_type: '1',
      login_sig: '',
      pt_uistyle: '40',
      aid: '716027609',
      daid: '383',
      pt_3rd_aid: '100497308',
      has_onekey: '1',
    }).toString();

  const resp = await fetch(pollUrl, {
    headers: {
      'User-Agent': DEFAULT_UA,
      Referer: 'https://xui.ptlogin2.qq.com/',
      Cookie: `qrsig=${sess.qrsig}`,
    },
    signal: AbortSignal.timeout(8000),
  });
  const body = await resp.text();
  const m = body.match(/ptuiCB\(\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*\)/);
  if (!m) {
    return { code: 801, message: '等待手机 QQ 扫码…', cookie: '' };
  }
  const status = m[1];
  const sigxUrl = m[3];
  const msg = m[5] || '';

  if (status === '66') return { code: 801, message: '请打开手机 QQ 扫一扫', cookie: '' };
  if (status === '67') return { code: 802, message: '已扫码，请在手机 QQ 点击确认登录', cookie: '' };
  if (status === '65' || status === '68') {
    qqQrSessions.delete(key);
    return { code: 800, message: msg || 'QQ 二维码已过期，请重新生成', cookie: '' };
  }
  if (status === '0' && sigxUrl) {
    qqQrSessions.delete(key);
    const cookieJar = new Map();
    for (const [k, v] of extractSetCookies(resp.headers).entries()) cookieJar.set(k, v);

    // Step 1: Follow check_sig without auto redirect to capture p_skey / skey / uin
    const sigResp = await fetch(sigxUrl, {
      redirect: 'manual',
      headers: {
        'User-Agent': DEFAULT_UA,
        Referer: 'https://xui.ptlogin2.qq.com/',
      },
      signal: AbortSignal.timeout(8000),
    });
    for (const [k, v] of extractSetCookies(sigResp.headers).entries()) cookieJar.set(k, v);

    const pSkey = cookieJar.get('p_skey') || cookieJar.get('skey') || '';
    const fallbackUin = String(cookieJar.get('uin') || cookieJar.get('p_uin') || '').replace(/^o+/i, '').replace(/^0+/, '');
    if (!pSkey) {
      return { code: 800, message: 'QQ 授权未返回 p_skey，请重试或改用微信扫码', cookie: '' };
    }

    // Step 2: Exchange p_skey for OAuth code via graph.qq.com/oauth2.0/authorize
    const gTk = calcGtk(pSkey);
    const jarHeader = [...cookieJar.entries()].map(([k, v]) => `${k}=${v}`).join('; ');
    const qqOAuthRedirect = 'https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/';
    const authForm = new URLSearchParams({
      response_type: 'code',
      client_id: '100497308',
      redirect_uri: qqOAuthRedirect,
      scope: 'get_user_info',
      state: 'state',
      switch: '',
      from_ptlogin: '1',
      src: '1',
      update_auth: '1',
      openapi: '1010_1030',
      g_tk: String(gTk),
      auth_time: String(Date.now()),
      ui: crypto.randomUUID().toUpperCase(),
    });
    const authResp = await fetch('https://graph.qq.com/oauth2.0/authorize', {
      method: 'POST',
      redirect: 'manual',
      headers: {
        'User-Agent': DEFAULT_UA,
        'Content-Type': 'application/x-www-form-urlencoded',
        Cookie: jarHeader,
        Referer: `https://graph.qq.com/oauth2.0/show?which=Login&display=pc&response_type=code&client_id=100497308&redirect_uri=${encodeURIComponent(qqOAuthRedirect)}&state=state&scope=get_user_info`,
      },
      body: authForm.toString(),
      signal: AbortSignal.timeout(8000),
    });
    const loc = authResp.headers.get('location') || '';
    let oauthCode = '';
    try {
      oauthCode = new URL(loc).searchParams.get('code') || '';
    } catch {
      const cm = loc.match(/[?&]code=([^&]+)/);
      oauthCode = cm ? decodeURIComponent(cm[1]) : '';
    }
    if (!oauthCode) {
      const em = loc.match(/[?&]error=([^&]+)/);
      const detail = em ? `（error=${em[1]}）` : '';
      return { code: 800, message: `未能换取 QQ 互联授权码${detail}，请重试或使用微信扫码`, cookie: '' };
    }

    // Step 3: Exchange OAuth code for QQ Music musicid + musickey
    const exchResp = await fetch(QQ_MUSICU_URL, {
      method: 'POST',
      headers: {
        'User-Agent': DEFAULT_UA,
        Referer: QQ_REFERER,
        Origin: 'https://y.qq.com',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        comm: { g_tk: 5381, platform: 'yqq', ct: 24, cv: 0, tmeAppID: 'qqmusic', tmeLoginType: '2' },
        req: {
          module: 'QQConnectLogin.LoginServer',
          method: 'QQLogin',
          param: { code: oauthCode },
        },
      }),
      signal: AbortSignal.timeout(10000),
    });
    const exchJson = parseQqJsonSafe(await exchResp.text());
    const loginData = exchJson?.req?.data || {};
    const cookie = buildCookieFromLoginData(loginData, '2', fallbackUin);
    if (!cookie) {
      return {
        code: 800,
        message: `QQ 授权成功，但换取 QQ 音乐凭证失败（code=${exchJson?.req?.code ?? 'unknown'}）`,
        cookie: '',
      };
    }
    return { code: 803, message: '手机 QQ 扫码登录成功！', cookie };
  }

  return { code: 801, message: msg || '等待扫码…', cookie: '' };
}

/* ==================== Account & Personal Playlists ==================== */

export async function verifyQqAccount(rawCookie) {
  const trimmed = String(rawCookie || '').trim();
  if (!trimmed) {
    return {
      loggedIn: false,
      uin: '',
      nickname: '',
      avatarUrl: '',
      hasKey: false,
      message: '未配置 QQ 音乐 Cookie（游客模式可浏览全站巅峰榜/歌单并试听免费曲目）',
    };
  }
  const { uin, keyst, euin } = parseQqCookieFields(trimmed);
  if (!uin) {
    return {
      loggedIn: false,
      uin: '',
      nickname: '',
      avatarUrl: '',
      hasKey: false,
      message: '未从 Cookie 中解析到 uin 字段，请从 y.qq.com 复制完整 Cookie',
    };
  }

  let creator = {};
  for (const profileUid of [uin, euin].filter((v, i, arr) => Boolean(v) && arr.indexOf(v) === i)) {
    const url = `https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid=${encodeURIComponent(profileUid)}&reqfrom=1&format=json`;
    const resp = await fetch(url, {
      headers: { 'User-Agent': DEFAULT_UA, Referer: QQ_REFERER, Cookie: trimmed },
      signal: AbortSignal.timeout(8000),
    });
    if (!resp.ok) throw new Error(`QQ 主页接口 HTTP ${resp.status}`);
    const json = parseQqJsonSafe(await resp.text());
    if (json?.data?.creator?.nick) {
      creator = json.data.creator;
      break;
    }
    if (!creator.headpic && json?.data?.creator) creator = json.data.creator;
  }
  const nickname = String(creator.nick || uin);
  const avatarUrl = upgradeHttps(creator.headpic || '');
  const hasKey = Boolean(keyst);
  const loggedIn = hasKey;
  const message = hasKey
    ? `已连接：${nickname} (QQ ${uin} · 已携带鉴权 Key)`
    : `已识别账号 ${nickname}，但缺少 qm_keyst（HttpOnly 字段），请改用扫码登录或从抓包请求头复制完整 Cookie`;

  return { loggedIn, uin, nickname, avatarUrl, hasKey, message };
}

export async function fetchQqUserPlaylists(rawCookie) {
  const trimmed = String(rawCookie || '').trim();
  const { uin, euin } = parseQqCookieFields(trimmed);
  if (!uin) return [];

  let json = {};
  for (const profileUid of [uin, euin].filter((v, i, arr) => Boolean(v) && arr.indexOf(v) === i)) {
    const url = `https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid=${encodeURIComponent(profileUid)}&reqfrom=1&format=json`;
    const resp = await fetch(url, {
      headers: { 'User-Agent': DEFAULT_UA, Referer: QQ_REFERER, Cookie: trimmed },
      signal: AbortSignal.timeout(8000),
    });
    if (!resp.ok) throw new Error(`获取 QQ 个人歌单失败 HTTP ${resp.status}`);
    json = parseQqJsonSafe(await resp.text());
    if (json?.data?.mymusic?.length || json?.data?.mydiss?.list?.length) break;
  }

  const out = [];
  const fav = json?.data?.mymusic?.[0];
  if (fav?.id) {
    out.push({
      id: String(fav.id),
      kind: 'qq-playlist',
      backend: 'qq',
      title: '我喜欢 (QQ 音乐)',
      subtitle: `${Number(fav.num0 || 0)} 首喜爱歌曲`,
      artworkUrl: upgradeHttps(fav.laypic || ''),
      badge: '我喜欢',
      trackCount: Number(fav.num0 || 0),
    });
  }
  for (const item of json?.data?.mydiss?.list || []) {
    const id = String(item?.dissid || '').trim();
    if (!id || id === '0') continue;
    out.push({
      id,
      kind: 'qq-playlist',
      backend: 'qq',
      title: decodeHtmlEntities(item.title || 'QQ 歌单'),
      subtitle: decodeHtmlEntities(item.subtitle || '自建歌单'),
      artworkUrl: upgradeHttps(item.picurl || ''),
      badge: 'QQ 歌单',
    });
  }
  return out;
}

/* ==================== Home / Search / Detail ==================== */

export async function fetchQqHome(cookie = '') {
  const json = await qqMusicu(
    {
      rec_square: {
        module: 'music.playlist.PlaylistSquare',
        method: 'GetRecommendFeed',
        param: { From: 0, Size: 12 },
      },
      toplist_all: {
        module: 'musicToplist.ToplistInfoServer',
        method: 'GetAll',
        param: {},
      },
      hot_songs: {
        module: 'musicToplist.ToplistInfoServer',
        method: 'GetDetail',
        param: { topId: 26, offset: 0, num: 12 },
      },
      new_albums: {
        module: 'newalbum.NewAlbumServer',
        method: 'get_new_album_info',
        param: { area: 1, sin: 0, num: 12 },
      },
    },
    cookie
  );

  const shelves = [];

  const recItems = [];
  for (const entry of (json?.rec_square?.data?.List || []).slice(0, 12)) {
    const basic = entry?.Playlist?.basic;
    const id = String(basic?.tid || '').trim();
    if (!id) continue;
    recItems.push({
      id,
      kind: 'qq-playlist',
      backend: 'qq',
      title: decodeHtmlEntities(basic.title || ''),
      subtitle: `by ${decodeHtmlEntities(basic.creator?.nick || 'QQ 音乐达人')}`,
      badge: '精选歌单',
      artworkUrl: upgradeHttps(basic.cover?.default_url || basic.cover?.medium_url || ''),
    });
  }
  if (recItems.length) {
    shelves.push({
      id: 'qq-rec-playlists',
      title: 'QQ 音乐 · 为你推荐歌单',
      subtitle: '广场高赞精选歌单',
      layout: 'hero',
      items: recItems,
    });
  }

  const hotTracks = (json?.hot_songs?.data?.songInfoList || [])
    .slice(0, 12)
    .map((v) => parseQqSong(v))
    .filter(Boolean);
  if (hotTracks.length) {
    shelves.push({
      id: 'qq-hot-songs',
      title: '巅峰热歌榜精选',
      subtitle: '点击播放并直连 QRC 逐字歌词',
      layout: 'tracks',
      tracks: hotTracks,
    });
  }

  const chartItems = [];
  for (const group of json?.toplist_all?.data?.group || []) {
    for (const item of group?.toplist || []) {
      if (!item?.topId) continue;
      chartItems.push({
        id: String(item.topId),
        kind: 'qq-toplist',
        backend: 'qq',
        title: decodeHtmlEntities(item.title || ''),
        subtitle: decodeHtmlEntities(item.updateTips || item.period || '巅峰榜'),
        badge: '巅峰榜',
        artworkUrl: upgradeHttps(item.frontPicUrl || item.headPicUrl || ''),
      });
      if (chartItems.length >= 12) break;
    }
    if (chartItems.length >= 12) break;
  }
  if (chartItems.length) {
    shelves.push({
      id: 'qq-toplists',
      title: 'QQ 音乐巅峰榜',
      subtitle: '热歌榜 · 新歌榜 · 飙升榜 · 流行指数榜',
      layout: 'cards',
      items: chartItems,
    });
  }

  const albItems = [];
  for (const item of (json?.new_albums?.data?.albums || []).slice(0, 12)) {
    const mid = String(item?.mid || '').trim();
    if (!mid) continue;
    const singers = (item.singers || []).map((s) => s?.name).filter(Boolean).join(' / ');
    albItems.push({
      id: mid,
      kind: 'qq-album',
      backend: 'qq',
      title: decodeHtmlEntities(item.name || ''),
      subtitle: decodeHtmlEntities(singers || 'QQ 音乐新碟'),
      badge: '新碟',
      artworkUrl: qqAlbumCover(mid),
    });
  }
  if (albItems.length) {
    shelves.push({
      id: 'qq-new-albums',
      title: '新碟首发',
      subtitle: 'QQ 音乐最新发行专辑',
      layout: 'cards',
      items: albItems,
    });
  }

  return { backend: 'qq', shelves };
}

function cleanSearchText(s) {
  return decodeHtmlEntities(String(s || '').replace(/<\/?em>/gi, '')).trim();
}

export function decodeQqJsonBytes(bytes) {
  let rawText = '';
  try {
    rawText = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch {
    try {
      rawText = new TextDecoder('gb18030').decode(bytes);
    } catch {
      rawText = new TextDecoder('utf-8').decode(bytes);
    }
  }
  let trimmed = rawText.replace(/^\uFEFF/, '').trim();
  if (!trimmed) return null;
  if (!trimmed.startsWith('{')) {
    const open = trimmed.indexOf('(');
    const close = trimmed.lastIndexOf(')');
    if (open >= 0 && close > open) {
      trimmed = trimmed.slice(open + 1, close).trim();
    }
  }
  try {
    return parseQqJsonSafe(trimmed);
  } catch {
    return null;
  }
}

async function fetchQqPublicJson(urls, timeoutMs = 6000) {
  for (const url of urls) {
    try {
      const resp = await fetch(url, {
        headers: {
          'User-Agent': DEFAULT_UA,
          Referer: QQ_REFERER,
          Accept: 'application/json, text/plain, */*',
        },
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (!resp.ok) continue;
      const parsed = decodeQqJsonBytes(new Uint8Array(await resp.arrayBuffer()));
      if (parsed && typeof parsed === 'object') return parsed;
    } catch {
      // try next mirror
    }
  }
  return null;
}

export function parseQqSearchSongsPayload(json) {
  const list = json?.s_song?.data?.body?.song?.list || json?.data?.song?.list || [];
  return list.map((v) => parseQqSong(v)).filter(Boolean);
}

export function parseQqSearchArtistsPayload(json) {
  const list =
    json?.s_art?.data?.body?.singer?.list ||
    json?.data?.singer?.list ||
    json?.data?.singer?.itemlist ||
    [];
  const seen = new Set();
  return list
    .map((v) => {
      const mid = String(v?.singerMID || v?.singerMid || v?.singer_mid || v?.mid || '').trim();
      const name = cleanSearchText(v?.singerName || v?.singer_name || v?.name || '');
      if (!mid || !name || seen.has(mid)) return null;
      seen.add(mid);
      return {
        id: mid,
        kind: 'qq-artist',
        backend: 'qq',
        title: name,
        subtitle: 'QQ 音乐艺人',
        badge: '艺人',
        artworkUrl:
          upgradeHttps(v?.singerPic || v?.singer_pic || v?.pic || '') ||
          `https://y.gtimg.cn/music/photo_new/T001R300x300M000${mid}.jpg`,
      };
    })
    .filter(Boolean);
}

export function parseQqSearchAlbumsPayload(json) {
  const list =
    json?.s_alb?.data?.body?.album?.list ||
    json?.data?.album?.list ||
    json?.data?.album?.itemlist ||
    [];
  const seen = new Set();
  return list
    .map((v) => {
      const mid = String(v?.albumMID || v?.mid || '').trim();
      const title = cleanSearchText(v?.albumName || v?.name || '');
      if (!mid || !title || seen.has(mid)) return null;
      seen.add(mid);
      const singer = cleanSearchText(v?.singerName || v?.singer || '');
      return {
        id: mid,
        kind: 'qq-album',
        backend: 'qq',
        title,
        subtitle: singer || 'QQ 音乐专辑',
        badge: '专辑',
        artworkUrl: upgradeHttps(v?.albumPic || v?.pic || '') || qqAlbumCover(mid),
      };
    })
    .filter(Boolean);
}

export function parseQqSearchPlaylistsPayload(json) {
  const list = json?.s_pl?.data?.body?.songlist?.list || json?.data?.list || [];
  const seen = new Set();
  return list
    .map((v) => {
      const id = String(v?.dissid || '').trim();
      const title = cleanSearchText(v?.dissname || '');
      if (!id || !title || seen.has(id)) return null;
      seen.add(id);
      const creator = cleanSearchText(v?.creator?.name || '');
      return {
        id,
        kind: 'qq-playlist',
        backend: 'qq',
        title,
        subtitle: creator || 'QQ 歌单',
        badge: '歌单',
        artworkUrl: upgradeHttps(v?.imgurl || ''),
      };
    })
    .filter(Boolean);
}

async function fetchPublicQqSearchSongs(q) {
  const urls = [
    ...QQ_PUBLIC_SEARCH_HOSTS.map(
      (host) =>
        `https://${host}/soso/fcgi-bin/client_search_cp?${new URLSearchParams({
          new_json: '1',
          p: '1',
          n: '20',
          w: q,
          format: 'json',
          inCharset: 'utf8',
          outCharset: 'utf-8',
        })}`
    ),
    `https://${QQ_PUBLIC_SEARCH_HOSTS[0]}/soso/fcgi-bin/search_for_qq_cp?${new URLSearchParams({
      format: 'json',
      p: '1',
      n: '20',
      w: q,
      inCharset: 'utf8',
      outCharset: 'utf-8',
    })}`,
  ];
  for (const url of urls) {
    const json = await fetchQqPublicJson([url]);
    if (json) {
      const parsed = parseQqSearchSongsPayload(json);
      if (parsed.length > 0) return parsed;
    }
  }
  return [];
}

async function fetchPublicQqSearchArtists(q) {
  for (const host of QQ_PUBLIC_SEARCH_HOSTS) {
    const url = `https://${host}/soso/fcgi-bin/client_search_cp?${new URLSearchParams({
      new_json: '1',
      t: '9',
      p: '1',
      n: '8',
      w: q,
      format: 'json',
      inCharset: 'utf8',
      outCharset: 'utf-8',
    })}`;
    const json = await fetchQqPublicJson([url]);
    if (json) {
      const parsed = parseQqSearchArtistsPayload(json);
      if (parsed.length > 0) return parsed;
    }
  }
  const smartJson = await fetchQqPublicJson(
    [
      `https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?${new URLSearchParams({
        format: 'json',
        inCharset: 'utf8',
        outCharset: 'utf-8',
        key: q,
      })}`,
    ],
    5000
  );
  return smartJson ? parseQqSearchArtistsPayload(smartJson) : [];
}

async function fetchPublicQqSearchAlbums(q) {
  for (const host of QQ_PUBLIC_SEARCH_HOSTS) {
    const url = `https://${host}/soso/fcgi-bin/client_search_cp?${new URLSearchParams({
      new_json: '1',
      t: '8',
      p: '1',
      n: '10',
      w: q,
      format: 'json',
      inCharset: 'utf8',
      outCharset: 'utf-8',
    })}`;
    const json = await fetchQqPublicJson([url]);
    if (json) {
      const parsed = parseQqSearchAlbumsPayload(json);
      if (parsed.length > 0) return parsed;
    }
  }
  return [];
}

async function fetchPublicQqSearchPlaylists(q) {
  for (const host of QQ_PUBLIC_SEARCH_HOSTS) {
    const url = `https://${host}/soso/fcgi-bin/client_music_search_songlist?${new URLSearchParams({
      remoteplace: 'txt.yqq.playlist',
      query: q,
      page_no: '0',
      num_per_page: '10',
      inCharset: 'utf8',
      outCharset: 'utf-8',
      format: 'json',
    })}`;
    const json = await fetchQqPublicJson([url]);
    if (json) {
      const parsed = parseQqSearchPlaylistsPayload(json);
      if (parsed.length > 0) return parsed;
    }
  }
  return [];
}

export async function searchQqCatalog(query, cookie = '') {
  const q = String(query || '').trim();
  if (!q) return { songs: [], playlists: [], albums: [], artists: [] };

  let songs = [];
  let artists = [];
  let albums = [];
  let playlists = [];

  if (String(cookie || '').trim()) {
    try {
      const json = await qqMusicu(
        {
          s_song: {
            module: 'music.search.SearchCgiService',
            method: 'DoSearchForQQMusicDesktop',
            param: { query: q, search_type: 0, num_per_page: 20, page_num: 1, grp: 1 },
          },
          s_art: {
            module: 'music.search.SearchCgiService',
            method: 'DoSearchForQQMusicDesktop',
            param: { query: q, search_type: 1, num_per_page: 8, page_num: 1 },
          },
          s_alb: {
            module: 'music.search.SearchCgiService',
            method: 'DoSearchForQQMusicDesktop',
            param: { query: q, search_type: 2, num_per_page: 10, page_num: 1, grp: 1 },
          },
          s_pl: {
            module: 'music.search.SearchCgiService',
            method: 'DoSearchForQQMusicDesktop',
            param: { query: q, search_type: 3, num_per_page: 10, page_num: 1 },
          },
        },
        cookie,
        5000
      );
      songs = parseQqSearchSongsPayload(json);
      artists = parseQqSearchArtistsPayload(json);
      albums = parseQqSearchAlbumsPayload(json);
      playlists = parseQqSearchPlaylistsPayload(json);
    } catch {
      // fall through to public shc6/shc endpoints
    }
  }

  const [pubSongs, pubArtists, pubAlbums, pubPlaylists] = await Promise.all([
    songs.length === 0 ? fetchPublicQqSearchSongs(q) : Promise.resolve(songs),
    artists.length === 0 ? fetchPublicQqSearchArtists(q) : Promise.resolve(artists),
    albums.length === 0 ? fetchPublicQqSearchAlbums(q) : Promise.resolve(albums),
    playlists.length === 0 ? fetchPublicQqSearchPlaylists(q) : Promise.resolve(playlists),
  ]);

  return {
    songs: songs.length ? songs : pubSongs,
    playlists: playlists.length ? playlists : pubPlaylists,
    albums: albums.length ? albums : pubAlbums,
    artists: artists.length ? artists : pubArtists,
  };
}

export async function fetchQqDetail(kind, id, titleHint = '', cookie = '') {
  if (kind === 'qq-toplist') {
    const topId = Number(id) || 26;
    const json = await qqMusicu(
      {
        top: {
          module: 'musicToplist.ToplistInfoServer',
          method: 'GetDetail',
          param: { topId, offset: 0, num: 60 },
        },
      },
      cookie
    );
    const meta = json?.top?.data?.data || {};
    const tracks = (json?.top?.data?.songInfoList || []).map((v) => parseQqSong(v)).filter(Boolean);
    return {
      id: String(id),
      kind: 'qq-toplist',
      backend: 'qq',
      title: decodeHtmlEntities(meta.title || titleHint || 'QQ 巅峰榜'),
      subtitle: decodeHtmlEntities(meta.titleDetail || 'QQ 音乐巅峰榜'),
      description: decodeHtmlEntities(meta.intro || ''),
      artworkUrl: upgradeHttps(meta.frontPicUrl || meta.headPicUrl || ''),
      tracks,
    };
  }

  if (kind === 'qq-album') {
    const json = await qqMusicu(
      {
        info: {
          module: 'music.musichallAlbum.AlbumInfoServer',
          method: 'GetAlbumDetail',
          param: { albumMid: String(id) },
        },
        songs: {
          module: 'music.musichallAlbum.AlbumSongList',
          method: 'GetAlbumSongList',
          param: { albumMid: String(id), begin: 0, num: 80 },
        },
      },
      cookie,
      10000,
      true
    );
    const basic = json?.info?.data?.basicInfo || {};
    const artworkUrl = qqAlbumCover(id);
    const singer = (json?.info?.data?.singer?.singerList || []).map((s) => s?.name).filter(Boolean).join(' / ');
    const tracks = (json?.songs?.data?.songList || [])
      .map((v) => parseQqSong(v?.songInfo || v, artworkUrl))
      .filter(Boolean);
    return {
      id: String(id),
      kind: 'qq-album',
      backend: 'qq',
      title: decodeHtmlEntities(basic.albumName || titleHint || 'QQ 音乐专辑'),
      subtitle: decodeHtmlEntities(singer || 'QQ 音乐专辑'),
      description: decodeHtmlEntities(basic.desc || ''),
      artworkUrl,
      tracks,
    };
  }

  if (kind === 'qq-artist') {
    const json = await qqMusicu(
      {
        songs: {
          module: 'musichall.song_list_server',
          method: 'GetSingerSongList',
          param: { singerMid: String(id), begin: 0, num: 50, order: 1 },
        },
      },
      cookie
    );
    const tracks = (json?.songs?.data?.songList || []).map((v) => parseQqSong(v?.songInfo || v)).filter(Boolean);
    return {
      id: String(id),
      kind: 'qq-artist',
      backend: 'qq',
      title: titleHint || 'QQ 音乐艺人',
      subtitle: `QQ 音乐艺人 · ${tracks.length} 首热门歌曲`,
      description: '',
      artworkUrl: `https://y.gtimg.cn/music/photo_new/T001R500x500M000${id}.jpg`,
      tracks,
    };
  }

  // Default: qq-playlist (`disstid`) paginated up to 400 songs
  const disstid = rawJsonUint(id);
  const firstJson = await qqMusicu(
    {
      pl: {
        module: 'music.srfDissInfo.aiDissInfo',
        method: 'uniform_get_Dissinfo',
        param: { disstid, userinfo: 1, tag: 1, song_begin: 0, song_num: 100 },
      },
    },
    cookie
  );
  const plData = firstJson?.pl?.data || {};
  const dir = plData.dirinfo || {};
  const totalHint = Number(plData.total_song_num || dir.songnum || 0);
  const seen = new Set();
  const tracks = [];
  const pushPage = (arr) => {
    let added = 0;
    for (const v of arr || []) {
      const tr = parseQqSong(v);
      if (tr && !seen.has(tr.id)) {
        seen.add(tr.id);
        tracks.push(tr);
        added += 1;
      }
    }
    return added;
  };
  pushPage(plData.songlist);

  for (let begin = 100; begin < Math.min(totalHint || 400, 400); begin += 100) {
    try {
      const nextJson = await qqMusicu(
        {
          pl: {
            module: 'music.srfDissInfo.aiDissInfo',
            method: 'uniform_get_Dissinfo',
            param: { disstid, userinfo: 0, tag: 0, song_begin: begin, song_num: 100 },
          },
        },
        cookie
      );
      const list = nextJson?.pl?.data?.songlist || [];
      if (!list.length || pushPage(list) === 0) break;
    } catch {
      break;
    }
  }

  return {
    id: String(id),
    kind: 'qq-playlist',
    backend: 'qq',
    title: decodeHtmlEntities(dir.title || titleHint || 'QQ 歌单'),
    subtitle: `${decodeHtmlEntities(dir.creator?.nick || 'QQ 音乐歌单')} · ${tracks.length} 首歌曲`,
    description: decodeHtmlEntities(dir.desc || ''),
    artworkUrl: upgradeHttps(dir.picurl || ''),
    tracks,
  };
}

/* ==================== Audio Stream Resolver ==================== */

const QQ_QUALITY_CHAINS = {
  flac: [
    ['F000', 'flac', '无损 FLAC', 900],
    ['M800', 'mp3', 'HQ 320k', 320],
    ['M500', 'mp3', '标准 128k', 128],
    ['C400', 'm4a', 'M4A 标准', 96],
  ],
  mp3_320: [
    ['M800', 'mp3', 'HQ 320k', 320],
    ['M500', 'mp3', '标准 128k', 128],
    ['C400', 'm4a', 'M4A 标准', 96],
  ],
  mp3_128: [
    ['M500', 'mp3', '标准 128k', 128],
    ['C400', 'm4a', 'M4A 标准', 96],
  ],
  m4a: [['C400', 'm4a', 'M4A 标准', 96]],
};

const QQ_KNOWN_FILE_PREFIXES = ['F000', 'M800', 'M500', 'C400', 'O600', 'RS01', 'AI00'];
const QQ_KNOWN_AUDIO_EXTS = new Set(['flac', 'mp3', 'm4a', 'ogg', 'wav']);

export function extractMediaMidFromQqFilename(filename) {
  const trimmed = String(filename || '').trim();
  if (trimmed.length <= 8) return null;
  const upper = trimmed.toUpperCase();
  const prefix = QQ_KNOWN_FILE_PREFIXES.find((p) => upper.startsWith(p));
  if (!prefix) return null;
  const afterPrefix = trimmed.slice(prefix.length);
  const dot = afterPrefix.lastIndexOf('.');
  if (dot <= 0) return null;
  const body = afterPrefix.slice(0, dot);
  if (body.length < 8 || !/^[A-Za-z0-9]+$/.test(body)) return null;
  return body;
}

export function isQqTrialStreamIndicator(purl, filename = '', info = null, { fallbackProbeWithoutCookie = false } = {}) {
  const p = String(purl || '').trim();
  const fn = String(filename || '').trim();
  if (/^(?:RS02|O400)/i.test(fn)) return true;
  if (/(?:^|\/)(?:RS02|O400)[A-Za-z0-9]+\./i.test(p)) return true;
  if (/[?&](?:is_try=1|try=1|trial=1|free_try=1)/i.test(p)) return true;
  if (Number(info?.is_try) === 1 || Number(info?.trial) === 1 || Number(info?.free_try) === 1) return true;
  // Unauthenticated filename-less fallback (usually C400 30s VIP preview) when requested quality was higher
  if (fallbackProbeWithoutCookie && /^C400/i.test(fn)) return true;
  return false;
}

function buildQqDirectStreamResult({
  purl,
  validSips,
  fallbackExt,
  qualityLabel,
  bitrateKbps,
  cookie,
  filename = '',
  info = null,
  fallbackProbeWithoutCookie = false,
}) {
  const primarySip = validSips[0] || 'https://ws.stream.qqmusic.qq.com/';
  const backupSips = validSips.slice(1);
  const full = (purl.startsWith('http') ? purl : `${primarySip}${purl}`).replace(/^http:\/\//i, 'https://');
  const backupUrls = purl.startsWith('http')
    ? []
    : backupSips
        .map((sip) => `${sip}${purl}`.replace(/^http:\/\//i, 'https://'))
        .filter((u) => u && u !== full);
  let resolvedExt = fallbackExt;
  try {
    const extMatch = new URL(full).pathname.match(/\.([a-z0-9]+)$/i);
    const urlExt = extMatch ? extMatch[1].toLowerCase() : '';
    if (QQ_KNOWN_AUDIO_EXTS.has(urlExt)) resolvedExt = urlExt;
  } catch {}
  const isTrial = isQqTrialStreamIndicator(purl, filename, info, { fallbackProbeWithoutCookie });
  return {
    url: full,
    backupUrls,
    referer: QQ_REFERER,
    cookie: String(cookie || '').trim(),
    ext: resolvedExt,
    qualityLabel: isTrial ? 'M4A 试听' : qualityLabel,
    bitrateKbps,
    isTrial,
  };
}

async function requestBatchVkeyStream(songMid, mediaMid, uinParam, tiers, cookie) {
  if (!tiers.length) return null;
  const filenames = tiers.map(([prefix, ext]) => `${prefix}${mediaMid}.${ext}`);
  const reqBody = {
    req_0: {
      module: 'vkey.GetVkeyServer',
      method: 'CgiGetVkey',
      param: {
        guid: '542516244',
        songmid: Array(tiers.length).fill(songMid),
        songtype: Array(tiers.length).fill(0),
        uin: uinParam,
        loginflag: 1,
        platform: '20',
        filename: filenames,
      },
    },
  };

  for (const webMode of [true, false]) {
    let vj;
    try {
      vj = await qqMusicu(reqBody, cookie, 8000, webMode);
    } catch {
      continue;
    }
    const data = vj?.req_0?.data;
    const infos = Array.isArray(data?.midurlinfo) ? data.midurlinfo : [];
    if (!infos.length) continue;

    const validSips = (Array.isArray(data?.sip) ? data.sip : [])
      .map((s) => String(s || '').trim())
      .filter((s) => /^https?:\/\//i.test(s));

    const purlByFile = new Map();
    const purlByTierPrefix = new Map();
    for (const info of infos) {
      const fn = String(info?.filename || '').trim();
      const purl = String(info?.purl || '').trim();
      if (fn && purl) {
        const lowerFn = fn.toLowerCase();
        purlByFile.set(lowerFn, purl);
        if (lowerFn.length >= 4) {
          const pfx = lowerFn.slice(0, 4);
          if (!purlByTierPrefix.has(pfx)) {
            purlByTierPrefix.set(pfx, purl);
          }
        }
      }
    }

    // 按音质从高到低挑选首个可用直链：支持精确 filename 与同档前缀（兼容服务端纠正真实 media_mid），
    // 同时严格禁止跨档错配（如 M500 MP3 绝不误标为 F000 FLAC）
    for (let idx = 0; idx < tiers.length; idx += 1) {
      const [prefix, ext, qualityLabel, bitrateKbps] = tiers[idx];
      const fn = filenames[idx];
      const tierPrefix = prefix.toLowerCase();
      let fallbackPurl = '';
      if (idx < infos.length) {
        const rowFn = String(infos[idx]?.filename || '').trim();
        const matchesTier =
          !rowFn ||
          rowFn.toLowerCase() === fn.toLowerCase() ||
          rowFn.toLowerCase().startsWith(tierPrefix);
        if (matchesTier) {
          fallbackPurl = String(infos[idx]?.purl || '').trim();
        }
      }
      const purl = purlByFile.get(fn.toLowerCase()) || purlByTierPrefix.get(tierPrefix) || fallbackPurl;
      if (!purl) continue;
      const matchedInfo =
        infos.find((i) => String(i?.purl || '').trim() === purl) || infos[idx] || null;
      return buildQqDirectStreamResult({
        purl,
        validSips,
        fallbackExt: ext,
        qualityLabel,
        bitrateKbps,
        cookie,
        filename: String(matchedInfo?.filename || fn),
        info: matchedInfo,
      });
    }
  }
  return null;
}

async function requestVkeyStreamWithFilename(songMid, uinParam, filename, ext, qualityLabel, bitrateKbps, cookie) {
  const param = {
    guid: '542516244',
    songmid: [songMid],
    songtype: [0],
    uin: uinParam,
    loginflag: 1,
    platform: '20',
  };
  if (filename) param.filename = [filename];
  const reqBody = {
    req_0: {
      module: 'vkey.GetVkeyServer',
      method: 'CgiGetVkey',
      param,
    },
  };

  let discoveredMediaMid = null;
  for (const webMode of [true, false]) {
    let vj;
    try {
      vj = await qqMusicu(reqBody, cookie, 8000, webMode);
    } catch {
      continue;
    }
    const data = vj?.req_0?.data;
    const info = Array.isArray(data?.midurlinfo) ? data.midurlinfo[0] : null;
    if (!info) continue;

    if (!discoveredMediaMid && info.filename) {
      discoveredMediaMid = extractMediaMidFromQqFilename(info.filename);
    }
    const purl = String(info.purl || '').trim();
    if (!purl) continue;

    const validSips = (Array.isArray(data?.sip) ? data.sip : [])
      .map((s) => String(s || '').trim())
      .filter((s) => /^https?:\/\//i.test(s));

    return {
      stream: buildQqDirectStreamResult({
        purl,
        validSips,
        fallbackExt: ext,
        qualityLabel,
        bitrateKbps,
        cookie,
        filename: String(info.filename || filename || ''),
        info,
        fallbackProbeWithoutCookie: !filename && !String(cookie || '').trim(),
      }),
      discoveredMediaMid,
    };
  }
  return { stream: null, discoveredMediaMid };
}

export async function resolveQqStream(
  rawSongMid,
  mediaMidOpt = '',
  quality = 'mp3_320',
  cookie = '',
  _expectedDurationSec = 0
) {
  const songMid = stripQqId(rawSongMid);
  if (!songMid) throw new Error('无效的 QQ 音乐 songmid');
  const mediaMid = String(mediaMidOpt || songMid).trim() || songMid;
  const { uin } = parseQqCookieFields(cookie);
  const uinParam = uin || '0';
  const chain = QQ_QUALITY_CHAINS[quality] || QQ_QUALITY_CHAINS.mp3_320;

  // 1) 一次性批量查询当前音质及以下全部降级档位（由串行多次压缩为 1 次往返，显著降低起播首响延迟）
  const batchStream = await requestBatchVkeyStream(songMid, mediaMid, uinParam, chain, cookie);
  if (batchStream) return batchStream;

  // 2) 若批量查询失败（例如收藏/歌单曲目缺失独立 media_mid，或个别节点不接受重复 songmid 批量数组）：
  //    先通过无 filename 查询探测真实 media_mid，若与当前 mediaMid 不同且需要更高音质则自动重试高音质档位
  const probed = await requestVkeyStreamWithFilename(songMid, uinParam, null, 'm4a', 'M4A 试听/标准', 96, cookie);
  if (
    probed.discoveredMediaMid &&
    probed.discoveredMediaMid.toLowerCase() !== mediaMid.toLowerCase() &&
    quality !== 'm4a'
  ) {
    const upgraded = await requestBatchVkeyStream(songMid, probed.discoveredMediaMid, uinParam, chain, cookie);
    if (upgraded) return upgraded;
  }

  // 3) 若批量无命中且用户偏好高于 M4A，再用真实 media_mid 单档兜底查询一次（规避个别节点批量拒签）
  if (!probed.stream && quality !== 'm4a' && chain.length > 0) {
    const [prefix, ext, qualityLabel, bitrateKbps] = chain[0];
    const effectiveMediaMid = probed.discoveredMediaMid || mediaMid;
    const single = await requestVkeyStreamWithFilename(
      songMid,
      uinParam,
      `${prefix}${effectiveMediaMid}.${ext}`,
      ext,
      qualityLabel,
      bitrateKbps,
      cookie
    );
    if (single.stream) return single.stream;
  }

  if (probed.stream) return probed.stream;

  throw new Error('该曲目在 QQ 音乐需要绿钻 VIP 或受版权限制（可在设置粘贴 QQ 音乐 Cookie 解锁）');
}

/* ==================== User Library & Liked Sync (v4.0.1 iOS Parity) ==================== */

async function fetchQqPlaylistTracksPaginated(disstid, cookie, maxTracks = 5000) {
  const all = [];
  let begin = 0;
  let pageSize = Math.max(1, Math.min(300, maxTracks));
  let totalExpected = null;
  let completedCleanly = true;
  let exhausted = false;

  while (begin < maxTracks) {
    const requestNum = Math.max(1, Math.min(pageSize, maxTracks - begin));
    let usedRequestNum = requestNum;
    let json = null;
    let lastErr = null;

    // 每页最多 3 次尝试（首轮失败自动降至 100/页并退避重试），减少大歌单因瞬时抖动/限流误判残缺分页
    for (let attempt = 0; attempt < 3; attempt += 1) {
      const attemptNum = attempt === 0 ? requestNum : Math.min(requestNum, 100);
      try {
        const res = await qqMusicu(
          {
            pl: {
              module: 'music.srfDissInfo.aiDissInfo',
              method: 'uniform_get_Dissinfo',
              param: {
                disstid: rawJsonUint(disstid),
                userinfo: begin === 0 ? 1 : 0,
                tag: begin === 0 ? 1 : 0,
                onlysonglist: begin === 0 ? 0 : 1,
                song_begin: begin,
                song_num: attemptNum,
              },
            },
          },
          cookie,
          12000
        );
        const plObj = res?.pl || {};
        if (typeof plObj.code === 'number' && plObj.code !== 0) {
          const err = new Error(`读取 QQ 音乐喜欢列表失败 (code ${plObj.code})`);
          err.statusCode = plObj.code;
          lastErr = err;
        } else {
          json = res;
          usedRequestNum = attemptNum;
          if (attempt > 0 && pageSize > 100) {
            pageSize = 100;
          }
          break;
        }
      } catch (err) {
        lastErr = err;
      }
      if (attempt < 2) {
        await new Promise((r) => setTimeout(r, attempt === 0 ? 250 : 600));
      }
    }

    if (!json) {
      if (begin === 0 && lastErr) throw lastErr;
      completedCleanly = false;
      break;
    }

    const plData = json?.pl?.data || {};
    const rawSongs = plData.songlist;
    if (!Array.isArray(rawSongs)) {
      if (begin > 0 && (totalExpected == null || begin >= totalExpected)) {
        // 尾页越界时服务端偶发省略 songlist 字段，按自然读完处理
        exhausted = true;
        break;
      }
      throw new Error('QQ 音乐喜欢列表响应缺少 songlist');
    }

    const totalCandidate =
      typeof plData.total_song_num === 'number'
        ? plData.total_song_num
        : typeof plData.dirinfo?.songnum === 'number'
          ? plData.dirinfo.songnum
          : null;
    if (totalCandidate != null && totalCandidate >= 0) {
      totalExpected = totalCandidate;
    }
    const hasMore = typeof plData.hasmore === 'number' ? plData.hasmore : null;

    if (rawSongs.length === 0) {
      if (totalExpected != null && totalExpected > 0 && begin < totalExpected) {
        completedCleanly = false;
      } else {
        exhausted = true;
      }
      break;
    }

    for (const v of rawSongs) {
      if (all.length >= maxTracks) break;
      const parsed = parseQqSong(v);
      if (parsed) all.push(parsed);
    }

    begin += rawSongs.length;
    const reachedExpected = totalExpected != null && begin >= totalExpected;
    if (reachedExpected) {
      exhausted = true;
      break;
    }
    if (hasMore === 0 || (hasMore == null && rawSongs.length < usedRequestNum)) {
      // Allow a small discrepancy for removed/unavailable songs, but reject large contradictory short pages (e.g. 0/200 or 10/200)
      if (totalExpected != null && totalExpected - begin > Math.max(5, Math.floor(totalExpected * 0.1))) {
        completedCleanly = false;
      } else {
        exhausted = true;
      }
      break;
    }
  }

  const capped = !exhausted && begin >= maxTracks && (totalExpected == null || begin < totalExpected);
  return {
    tracks: all,
    isComplete: completedCleanly && exhausted,
    isCapped: completedCleanly && capped,
  };
}

export async function fetchQqUserLibraryOverview(rawCookie = '', maxTracks = 5000, fallbackLikedDisstid = '') {
  const cookie = String(rawCookie || '').trim();
  const fields = parseQqCookieFields(cookie);
  if (!fields.uin || !fields.keyst) {
    const err = new Error('请先登录 QQ 音乐账号');
    err.statusCode = 401;
    throw err;
  }

  const gtk = calcGtk(fields.keyst);
  let likedDisstid = '';
  let likedDirId = 201;
  const createdPlaylists = [];
  const collectedPlaylists = [];

  // 0) 优先走 musicu PlaylistBaseRead（使用 64 位精确整数 JSON.rawJSON，完整兼容微信 19 位 wxuin 与 QQ 号）
  try {
    if (/^\d+$/.test(fields.uin) && fields.uin !== '0') {
      const reqBody = {
        req: {
          module: 'music.musicasset.PlaylistBaseRead',
          method: 'GetPlaylistBase',
          param: { uin: rawJsonUint(fields.uin), v_dirId: [201] },
        },
      };
      for (const webMode of [false, true]) {
        try {
          const muRes = await qqMusicu(reqBody, cookie, 8000, webMode);
          const mapData = muRes?.req?.data?.map_playlist || muRes?.req?.data?.v_playlist?.[0];
          const entry = mapData?.['201'] || mapData;
          const tid = String(entry?.tid ?? entry?.disstid ?? '').trim();
          if (tid && tid !== '0') {
            likedDisstid = tid;
            likedDirId = 201;
            break;
          }
        } catch {}
      }
    }
  } catch {}

  // 1) profile_homepage 获取系统「我喜欢」(dirid=201) 与自建歌单（微信账号同时支持 euin 兜底）
  const profileUserIds = [fields.uin, fields.euin].filter(
    (v, i, arr) => Boolean(v) && arr.indexOf(v) === i
  );
  for (const profileUid of profileUserIds) {
    if (likedDisstid && createdPlaylists.length > 0) break;
    try {
      const hpUrl = `https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?${new URLSearchParams({
        g_tk: String(gtk),
        uin: fields.uin,
        format: 'json',
        inCharset: 'utf-8',
        outCharset: 'utf-8',
        notice: '0',
        platform: 'yqq.json',
        needNewCode: '0',
        cid: '205360838',
        ct: '20',
        userid: profileUid,
        reqfrom: '1',
        reqtype: '0',
      })}`;
      const resp = await fetch(hpUrl, {
        headers: { 'User-Agent': DEFAULT_UA, Referer: QQ_REFERER, Cookie: cookie },
        signal: AbortSignal.timeout(10000),
      });
      if (resp.ok) {
        const root = decodeQqJsonBytes(Buffer.from(await resp.arrayBuffer()));
        const d = root?.data || {};
        if (!likedDisstid && Array.isArray(d.mymusic)) {
          for (const entry of d.mymusic) {
            const idStr = String(entry?.id ?? '').trim();
            const title = decodeHtmlEntities(entry?.title || '');
            if (idStr && idStr !== '0' && (title.includes('喜欢') || Number(entry?.type) === 1)) {
              likedDisstid = idStr;
              break;
            }
          }
        }
        for (const item of d.mydiss?.list || []) {
          const tid = String(item?.dissid ?? '').trim();
          const dirid = Number(item?.dirid || 0);
          const title = decodeHtmlEntities(item?.title || '').trim();
          const pic = upgradeHttps(item?.picurl || '');
          const sub = decodeHtmlEntities(item?.subtitle || '').trim();
          if (dirid === 201) {
            if (!likedDisstid && tid && tid !== '0') likedDisstid = tid;
            likedDirId = 201;
            continue;
          }
          if (!tid || tid === '0' || !title) continue;
          if (!createdPlaylists.some((c) => c.id === tid)) {
            createdPlaylists.push({
              id: tid,
              kind: 'qq-playlist',
              backend: 'qq',
              title,
              subtitle: sub || '自建歌单',
              badge: '自建',
              artworkUrl: pic,
            });
          }
        }
      }
    } catch {}
  }

  // 2) 兜底 fcg_user_created_diss 补齐自建歌单与系统「我喜欢」
  if (!likedDisstid || createdPlaylists.length === 0) {
    try {
      const createdUrl = `https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?${new URLSearchParams({
        hostuin: fields.uin,
        sin: '0',
        size: '60',
        g_tk: String(gtk),
        format: 'json',
        inCharset: 'utf8',
        outCharset: 'utf-8',
        platform: 'yqq.json',
        needNewCode: '0',
      })}`;
      const resp = await fetch(createdUrl, {
        headers: { 'User-Agent': DEFAULT_UA, Referer: QQ_REFERER, Cookie: cookie },
        signal: AbortSignal.timeout(10000),
      });
      if (resp.ok) {
        const root = decodeQqJsonBytes(Buffer.from(await resp.arrayBuffer()));
        for (const item of root?.data?.disslist || []) {
          const tid = String(item?.tid ?? '').trim();
          const dirid = Number(item?.dirid || 0);
          const name = decodeHtmlEntities(item?.diss_name || '').trim();
          const count = Number(item?.song_cnt || 0);
          const pic = upgradeHttps(item?.diss_cover || '');
          if (dirid === 201 || name === '我喜欢') {
            if (!likedDisstid && tid && tid !== '0') likedDisstid = tid;
            likedDirId = dirid > 0 ? dirid : 201;
            continue;
          }
          if (!tid || tid === '0' || !name) continue;
          if (!createdPlaylists.some((c) => c.id === tid)) {
            createdPlaylists.push({
              id: tid,
              kind: 'qq-playlist',
              backend: 'qq',
              title: name,
              subtitle: `${count} 首 · 自建歌单`,
              badge: '自建',
              artworkUrl: pic,
              trackCount: count,
            });
          }
        }
      }
    } catch {}
  }

  // 3) 读取收藏歌单
  try {
    const colUrl = `https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?${new URLSearchParams({
      g_tk: String(gtk),
      uin: fields.uin,
      format: 'json',
      inCharset: 'utf8',
      outCharset: 'utf-8',
      platform: 'yqq.json',
      needNewCode: '0',
      cid: '205360956',
      userid: fields.uin,
      reqtype: '3',
      sin: '0',
      ein: '50',
    })}`;
    const resp = await fetch(colUrl, {
      headers: { 'User-Agent': DEFAULT_UA, Referer: QQ_REFERER, Cookie: cookie },
      signal: AbortSignal.timeout(10000),
    });
    if (resp.ok) {
      const root = decodeQqJsonBytes(Buffer.from(await resp.arrayBuffer()));
      for (const item of root?.data?.cdlist || []) {
        const tid = String(item?.dissid ?? '').trim();
        const name = decodeHtmlEntities(item?.dissname || '').trim();
        if (!tid || tid === '0' || !name) continue;
        const count = Number(item?.songnum || 0);
        const nick = decodeHtmlEntities(item?.nickname || '').trim();
        const pic = upgradeHttps(item?.logo || '');
        collectedPlaylists.push({
          id: tid,
          kind: 'qq-playlist',
          backend: 'qq',
          title: name,
          subtitle: nick ? `by ${nick} · ${count} 首` : `${count} 首 · 收藏歌单`,
          badge: '收藏',
          artworkUrl: pic,
          trackCount: count,
        });
      }
    }
  } catch {}

  // 兜底：若老接口短时未返回 dirid=201，则复用同账号已缓存的 likedDisstid 直连 musicu 拉全量曲目
  if (!likedDisstid) {
    const cachedId = String(fallbackLikedDisstid || '').trim();
    if (/^\d+$/.test(cachedId) && cachedId !== '0') {
      likedDisstid = cachedId;
    }
  }

  // 4) 分页读取「我喜欢」全量曲目（取消 300 首限制，最多 5000 首）
  let likedTracks = [];
  let isComplete = false;
  let isCapped = false;
  if (likedDisstid && /^\d+$/.test(likedDisstid) && likedDisstid !== '0') {
    const pageRes = await fetchQqPlaylistTracksPaginated(likedDisstid, cookie, maxTracks);
    likedTracks = pageRes.tracks;
    isComplete = pageRes.isComplete;
    isCapped = pageRes.isCapped;
  }

  if (!(/^\d+$/.test(likedDisstid) && likedDisstid !== '0') && createdPlaylists.length === 0 && collectedPlaylists.length === 0) {
    const err = new Error('未读取到 QQ 音乐资料库，请稍后重试或重新登录');
    err.statusCode = 502;
    throw err;
  }

  return {
    likedContainerId: likedDisstid || null,
    likedDirId,
    likedTracks,
    createdPlaylists,
    collectedPlaylists,
    likedSongKeys: likedTracks.map((t) => `qq:song_mid:${stripQqId(t.rawId || t.id)}`),
    coverage: likedDisstid && isComplete ? 'complete' : isCapped ? 'capped' : 'partial',
  };
}

export async function setQqSongFavorite(track, like, rawCookie = '', likedDirId = 201) {
  const cookie = String(rawCookie || '').trim();
  const fields = parseQqCookieFields(cookie);
  if (!fields.uin || !fields.keyst) {
    return { ok: false, message: '请先登录 QQ 音乐账号' };
  }
  const songMid = stripQqId(track?.rawId || track?.id);
  if (!songMid) {
    return { ok: false, message: '缺少 QQ 音乐歌曲 MID' };
  }

  let numericId = Number(track?.qqSongId || 0);
  if (!Number.isFinite(numericId) || numericId <= 0) {
    try {
      const detail = await qqMusicu(
        {
          songinfo: {
            module: 'music.pf_song_detail_svr',
            method: 'get_song_detail_yqq',
            param: { song_mid: songMid, song_type: 0 },
          },
        },
        cookie,
        6000
      );
      const idVal = Number(detail?.songinfo?.data?.track_info?.id || 0);
      if (Number.isFinite(idVal) && idVal > 0) numericId = idVal;
    } catch {}
  }
  if (!Number.isFinite(numericId) || numericId <= 0) {
    return { ok: false, message: '未能解析 QQ 音乐歌曲数字 ID' };
  }

  // 1) 首选 musicu PlaylistDetailWrite
  try {
    const res = await qqMusicu(
      {
        req: {
          module: 'music.musicasset.PlaylistDetailWrite',
          method: like ? 'AddSonglist' : 'DelSonglist',
          param: {
            dirId: Number(likedDirId) || 201,
            v_songInfo: [{ songType: 0, songId: Math.trunc(numericId) }],
          },
        },
      },
      cookie,
      10000
    );
    const code = res?.req?.code;
    if (code === 0) return { ok: true, method: 'musicu' };
    if (code === 1000 || code === 2001 || code === 401) {
      return { ok: false, message: 'QQ 音乐登录态已过期，请重新扫码登录' };
    }
  } catch {}

  // 2) 兜底经典 Web 接口
  const gtk = calcGtk(fields.keyst);
  const endpoint = like
    ? `https://c.y.qq.com/splcloud/fcgi-bin/fcg_music_add2songdir.fcg?g_tk=${gtk}`
    : `https://c.y.qq.com/qzone/fcg-bin/fcg_music_delbatchsong.fcg?g_tk=${gtk}`;
  const bodyStr = like
    ? `loginUin=${fields.uin}&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq.post&needNewCode=0&uin=${fields.uin}&midlist=${encodeURIComponent(songMid)}&typelist=13&dirid=${Number(likedDirId) || 201}&addtype=&formsender=4&source=153&r2=0&r3=1&utf8=1&g_tk=${gtk}`
    : `loginUin=${fields.uin}&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq.post&needNewCode=0&uin=${fields.uin}&dirid=${Number(likedDirId) || 201}&ids=${Math.trunc(numericId)}&source=103&types=3&formsender=4&flag=2&utf8=1&from=3&g_tk=${gtk}`;

  const resp = await fetch(endpoint, {
    method: 'POST',
    headers: {
      'User-Agent': DEFAULT_UA,
      Referer: QQ_REFERER,
      Origin: 'https://y.qq.com',
      Cookie: cookie,
      'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
    },
    body: bodyStr,
    signal: AbortSignal.timeout(10000),
  });
  if (!resp.ok) {
    return { ok: false, message: 'QQ 音乐收藏写入未响应' };
  }
  const obj = decodeQqJsonBytes(Buffer.from(await resp.arrayBuffer()));
  if (obj?.code === 0) return { ok: true, method: 'web_cgi' };
  return { ok: false, message: obj?.msg || `QQ 音乐拒绝写入 (code ${obj?.code ?? -1})` };
}

/* ==================== Immersive Artist & Album Profiles (1:1 iOS v4.0.1) ==================== */

function parseQqWikiXml(xml) {
  const raw = String(xml || '');
  if (!raw) return { desc: '', birthPlace: '', birthday: '' };
  const descMatch = raw.match(/<desc>(?:<!\[CDATA\[)?([\s\S]*?)(?:\]\]>)?<\/desc>/i);
  const desc = cleanEditorialText(descMatch ? descMatch[1] : '');
  const extractBasic = (label) => {
    const re = new RegExp(
      `<key>(?:<!\\[CDATA\\[)?${label}(?:\\]\\]>)?<\\/key>\\s*<value>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?<\\/value>`,
      'i'
    );
    const m = raw.match(re);
    return m ? cleanEditorialText(m[1]) : '';
  };
  const birthPlace = extractBasic('出生地') || extractBasic('国籍');
  const birthday = extractBasic('出生日期') || extractBasic('生日');
  return { desc, birthPlace, birthday };
}

/** 轻量智能联想（对繁体/英文别名如「周杰倫」「Jay Chou」「太阳之子」匹配度极高） */
async function fetchQqSmartboxCards(query) {
  const q = String(query || '').trim();
  if (!q) return { artists: [], albums: [] };
  const url = `https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?${new URLSearchParams({
    format: 'json',
    inCharset: 'utf8',
    outCharset: 'utf-8',
    key: q,
  })}`;
  const obj = await fetchQqPublicJson([url], 4500);
  if (!obj) return { artists: [], albums: [] };
  return {
    artists: parseQqSearchArtistsPayload(obj),
    albums: parseQqSearchAlbumsPayload(obj),
  };
}

export async function fetchQqArtistProfile(
  mid,
  nameHint = '',
  cookie = '',
  { requireReliableMatch = false } = {}
) {
  let resolvedMid = String(mid || '').trim().replace(/^qq-artist:|^qq:/i, '');
  const cleanHint = String(nameHint || '').trim();
  const primaryHint =
    cleanHint.split(/\s*(?:\/|、|&|,|\bfeat\.?|\bft\.?)\s*/i)[0]?.trim() || cleanHint;
  const searchHints = [cleanHint, primaryHint]
    .map((h) => toSimplifiedChinese(h) || h)
    .filter((h, i, arr) => Boolean(h) && arr.indexOf(h) === i);

  const pickArtistFromList = (artists, rawQuery, allowLooseFirst) => {
    const list = Array.isArray(artists) ? artists : [];
    const normQ = normalizeMatchToken(rawQuery);
    const exact = list.find((a) => normalizeMatchToken(a.title) === normQ);
    if (exact?.id) return String(exact.id).trim();
    const aliasHit = list.find((a) => isReliableArtistNameMatch(rawQuery, a.title));
    if (aliasHit?.id) return String(aliasHit.id).trim();
    if (allowLooseFirst && list[0]?.id) return String(list[0].id).trim();
    return '';
  };

  if (!resolvedMid && searchHints.length > 0) {
    for (const hint of searchHints) {
      // 优先用轻量 smartbox_new.fcg（毫秒级命中繁简名与官方英文别名，如「周杰倫」「Jay Chou」「邓紫棋」-> 官方艺人）
      const smart = await fetchQqSmartboxCards(hint);
      const isAsciiAlias = /^[\x20-\x7E]+$/.test(hint);
      resolvedMid = pickArtistFromList(smart.artists, hint, isAsciiAlias);
      if (resolvedMid) break;

      const sr = await searchQqCatalog(hint, cookie);
      resolvedMid = pickArtistFromList(sr.artists, hint, !requireReliableMatch);
      if (resolvedMid) break;
    }
  }
  if (!resolvedMid) {
    throw new Error('未找到该 QQ 音乐艺人信息');
  }

  const json = await qqMusicu(
    {
      songs: {
        module: 'musichall.song_list_server',
        method: 'GetSingerSongList',
        param: { singerMid: resolvedMid, begin: 0, num: 50, order: 1 },
      },
      albums: {
        module: 'music.musichallAlbum.AlbumListServer',
        method: 'GetAlbumList',
        param: { singerMid: resolvedMid, begin: 0, num: 50, order: 0 },
      },
      detail: {
        module: 'music.musichallSinger.SingerInfoInter',
        method: 'GetSingerDetail',
        param: {
          singer_mids: [resolvedMid],
          pic: 1,
          group_singer: 1,
          wiki_singer: 1,
          ex_singer: 1,
        },
      },
    },
    cookie,
    10000,
    true
  );

  const songList = json?.songs?.data?.songList || [];
  const topSongs = songList.map((v) => parseQqSong(v?.songInfo || v)).filter(Boolean);
  const singerInfo = (json?.detail?.data?.singer_list || [])[0] || {};
  const basicInfo = singerInfo.basic_info || {};
  const exInfo = singerInfo.ex_info || {};
  const picInfo = singerInfo.pic || {};
  const wikiParsed = parseQqWikiXml(singerInfo.wiki);

  const resolvedName =
    decodeHtmlEntities(basicInfo.name || '').trim() ||
    cleanHint ||
    topSongs[0]?.artist ||
    'QQ 音乐艺人';
  const heroPic = upgradeHttps(picInfo.pic || '').replace(/T001R300x300/i, 'T001R800x800');
  const pmid = String(basicInfo.singer_pmid || '').trim();
  const finalHero =
    heroPic ||
    (pmid
      ? `https://y.gtimg.cn/music/photo_new/T001R800x800M000${pmid}.jpg`
      : `https://y.gtimg.cn/music/photo_new/T001R800x800M000${resolvedMid}.jpg`);
  const exDesc = cleanEditorialText(exInfo.desc || '');
  const biography = (wikiParsed.desc.length > exDesc.length ? wikiParsed.desc : exDesc) || null;
  const originPlace =
    decodeHtmlEntities(exInfo.birth_place || '').trim() || wikiParsed.birthPlace || null;
  const rawBirth = decodeHtmlEntities(exInfo.birthday || '').trim() || wikiParsed.birthday;
  const birthDate = formatChineseDate(rawBirth) || rawBirth || null;
  const rawGenre = typeof exInfo.genre === 'string' ? decodeHtmlEntities(exInfo.genre).trim() : '';
  const genre = rawGenre && !/^\d+$/.test(rawGenre) ? rawGenre : null;

  const rawAlbums = json?.albums?.data?.albumList || [];
  const allAlbumCards = rawAlbums
    .map((item) => {
      const amid = String(item?.albumMid || item?.album_mid || '').trim();
      const title = decodeHtmlEntities(item?.albumName || item?.album_name || '').trim();
      if (!amid || !title) return null;
      const pub = String(item?.publishDate || item?.pub_time || '').trim();
      const year = pub.length >= 4 ? pub.slice(0, 4) : undefined;
      const dateStr = formatChineseDate(pub) || undefined;
      const albumType = decodeHtmlEntities(item?.albumType || '').trim();
      return {
        id: amid,
        kind: 'qq-album',
        backend: 'qq',
        title,
        subtitle: resolvedName,
        description: albumType || undefined,
        badge: albumType || '专辑',
        artworkUrl: `https://y.gtimg.cn/music/photo_new/T002R500x500M000${amid}.jpg`,
        trackCount: Number(item?.totalNum || item?.song_count || 0) || undefined,
        releaseDate: dateStr,
        releaseYear: year,
        artistId: resolvedMid,
      };
    })
    .filter(Boolean);

  const classified = classifyArtistReleases(allAlbumCards);

  return {
    id: resolvedMid,
    backend: 'qq',
    name: resolvedName,
    artworkUrl: finalHero,
    originPlace,
    birthDate,
    genre,
    biography,
    latestRelease: classified.latestRelease,
    topSongs,
    essentialAlbums: classified.essentialAlbums,
    albums: classified.albums,
    singlesAndEPs: classified.singlesAndEPs,
  };
}

export async function fetchQqAlbumProfile(mid, titleHint = '', artistHint = '', cookie = '') {
  let resolvedMid = String(mid || '').trim().replace(/^qq-album:|^qq:/i, '');
  const cleanTitle = String(titleHint || '').trim();
  const cleanArtist = String(artistHint || '').trim();
  const simplifiedTitle = toSimplifiedChinese(cleanTitle) || cleanTitle;
  const simplifiedArtist = toSimplifiedChinese(cleanArtist) || cleanArtist;
  if (!resolvedMid) {
    const normTitle = normalizeMatchToken(cleanTitle);
    const normArtist = normalizeMatchToken(cleanArtist);
    const matchAlbum = (cards) =>
      (cards || []).find((c) => {
        const ct = normalizeMatchToken(c.title);
        const ca = normalizeMatchToken(c.subtitle);
        const titleOk = normTitle && (ct === normTitle || ct.includes(normTitle) || normTitle.includes(ct));
        const artistOk = !normArtist || ca === normArtist || ca.includes(normArtist) || normArtist.includes(ca);
        return titleOk && artistOk;
      }) ||
      (cards || []).find((c) => normTitle && normalizeMatchToken(c.title) === normTitle);

    if (simplifiedTitle) {
      const smart = await fetchQqSmartboxCards(simplifiedTitle);
      const hit = matchAlbum(smart.albums);
      if (hit?.id) resolvedMid = String(hit.id).trim();
    }
    if (!resolvedMid) {
      const q = `${simplifiedTitle} ${simplifiedArtist}`.trim();
      if (q) {
        const sr = await searchQqCatalog(q, cookie);
        const hit =
          matchAlbum(sr.albums) ||
          (sr.albums || []).find((c) => normTitle && normalizeMatchToken(c.title).includes(normTitle)) ||
          (!normArtist ? (sr.albums || [])[0] : null);
        if (hit?.id) resolvedMid = String(hit.id).trim();
      }
    }
  }
  if (!resolvedMid) {
    throw new Error('未找到该 QQ 音乐专辑信息');
  }

  const json = await qqMusicu(
    {
      info: {
        module: 'music.musichallAlbum.AlbumInfoServer',
        method: 'GetAlbumDetail',
        param: { albumMid: resolvedMid },
      },
      songs: {
        module: 'music.musichallAlbum.AlbumSongList',
        method: 'GetAlbumSongList',
        param: { albumMid: resolvedMid, begin: 0, num: 100 },
      },
    },
    cookie,
    10000,
    true
  );

  const infoData = json?.info?.data || {};
  const basic = infoData.basicInfo || {};
  const company = infoData.company || {};
  const singerList = infoData?.singer?.singerList || [];
  const singers = singerList.map((s) => decodeHtmlEntities(s?.name || '').trim()).filter(Boolean).join(' / ');
  const primaryArtistId = singerList[0]?.mid ? String(singerList[0].mid).trim() : undefined;
  const art = `https://y.gtimg.cn/music/photo_new/T002R800x800M000${resolvedMid}.jpg`;
  const tracks = (json?.songs?.data?.songList || [])
    .map((v) => parseQqSong(v?.songInfo || v, art))
    .filter(Boolean)
    .sort((a, b) => {
      const da = a.discNumber || 1;
      const db = b.discNumber || 1;
      if (da !== db) return da - db;
      const ta = a.trackNumber || 9999;
      const tb = b.trackNumber || 9999;
      return ta - tb;
    });

  const pubDateRaw = String(basic.publishDate || '').trim();
  const releaseYear = pubDateRaw.length >= 4 ? pubDateRaw.slice(0, 4) : null;
  const releaseDate = formatChineseDate(pubDateRaw);
  const genre = decodeHtmlEntities(basic.genre || '').trim() || null;
  const label = decodeHtmlEntities(company.name || '').trim() || null;
  const editorialNotes = cleanEditorialText(basic.desc || '') || null;
  const isHiRes = tracks.some((t) => (t.traits || []).includes('hi-res'));
  const isLossless = isHiRes || tracks.some((t) => (t.traits || []).includes('lossless'));

  return {
    id: resolvedMid,
    backend: 'qq',
    title: decodeHtmlEntities(basic.albumName || '').trim() || cleanTitle || 'QQ 音乐专辑',
    artist: singers || cleanArtist || 'QQ 音乐艺人',
    artistId: primaryArtistId,
    artworkUrl: art,
    genre,
    releaseYear,
    releaseDate,
    recordLabel: label,
    copyright: label ? `℗ ${releaseYear || ''} ${label}`.trim() : null,
    editorialNotes,
    isLossless,
    isHiRes,
    trackCount: Math.max(tracks.length, Number(basic.totalNum || 0)),
    tracks,
  };
}
