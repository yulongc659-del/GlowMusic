import { execFile, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { Readable } from 'node:stream';
import { fileURLToPath } from 'node:url';
import {
  LYRIC_SOURCE_PREFS,
  normalizeTrackQuery,
  prewarmLyricsIndexes,
  resolveAutoLyrics,
  setLyricsCacheDir,
} from './lyricsFetcher.mjs';
import {
  exportLibraryBundle,
  importLibraryBundle,
  loadLibraryState,
  recordRecentTrack,
  setFavoriteTrack,
  setLibraryDataDir,
  setLocalLibraryTrack,
  setStarredTrack,
} from './libraryStore.mjs';
import { createMacOsMusicWorker } from './macosMusicWorker.mjs';
import {
  fetchNeteaseDetail,
  fetchNeteaseHome,
  fetchNeteaseLikedIds,
  fetchNeteaseUserLibraryOverview,
  fetchNeteaseUserPlaylists,
  normalizeNeteaseCookie,
  pollNeteaseQrLogin,
  resolveNeteaseStream,
  searchNeteaseCatalog,
  setNeteaseTrackLiked,
  startNeteaseQrLogin,
  verifyNeteaseAccount,
} from './neteaseService.mjs';
import {
  hasMismatchedEditionTag,
  normalize as normalizeMatchKey,
  toSimplifiedChinese,
} from './providers/tcrrryMatch.mjs';
import {
  fetchQqDetail,
  fetchQqHome,
  fetchQqUserLibraryOverview,
  fetchQqUserPlaylists,
  pollQqQrLogin,
  resolveQqStream,
  searchQqCatalog,
  setQqSongFavorite,
  startQqQrLogin,
  verifyQqAccount,
} from './qqService.mjs';
import {
  fetchKugouDetail,
  fetchKugouUserLibraryOverview,
  getKugouSessionFromSettings,
  parseManualKugouCredentials,
  pollKugouQrLogin,
  resolveKugouStream,
  searchKugouCatalog,
  setKugouSongFavorite,
  startKugouQrLogin,
  verifyKugouAccount,
} from './kugouService.mjs';
import {
  fetchUnifiedAlbumProfile,
  fetchUnifiedArtistProfile,
} from './catalogProfileService.mjs';
import {
  createPlatformSyncCoordinator,
  normalizeStrictOrigin,
  setPlatformMirrorsDir,
  SYNC_PLATFORMS,
} from './platformSyncStore.mjs';
import {
  getPublicSettings,
  loadSettings,
  saveSettings,
  setSettingsDataDir,
  VALID_STOREFRONTS,
} from './settingsStore.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
let runtimeDataDir = process.env.GLOW_DATA_DIR ? path.resolve(process.env.GLOW_DATA_DIR) : __dirname;
let runtimeWorkerScript = path.join(__dirname, 'smtc-worker.ps1');
let runtimeCmdFile = path.join(runtimeDataDir, '.smtc-cmd.txt');
let runtimeStaticDir = '';
let runtimePort = Number(process.env.BRIDGE_PORT || 5174);
const LAN_ENABLED = process.argv.includes('--lan') || process.env.BRIDGE_LAN === '1';
let runtimeHost = process.env.BRIDGE_HOST || (LAN_ENABLED ? '0.0.0.0' : '127.0.0.1');
let isShuttingDown = false;
let workerRestartTimer = null;

const STATIC_MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.ttf': 'font/ttf',
  '.otf': 'font/otf',
};

function tryServeStaticAsset(req, res, pathname) {
  if (!runtimeStaticDir || (req.method !== 'GET' && req.method !== 'HEAD')) return false;
  if (pathname.startsWith('/api/')) return false;

  const rootResolved = path.resolve(runtimeStaticDir);
  let decodedPath = pathname;
  try {
    decodedPath = decodeURIComponent(pathname);
  } catch {
    return false;
  }
  const cleanRel = decodedPath.replace(/^\/+/, '').replace(/\\/g, '/');
  let targetPath = path.resolve(rootResolved, cleanRel || 'index.html');
  const relFromRoot = path.relative(rootResolved, targetPath);
  if (relFromRoot.startsWith('..') || path.isAbsolute(relFromRoot)) return false;

  if (!fs.existsSync(targetPath) || fs.statSync(targetPath).isDirectory()) {
    if (cleanRel.includes('.')) return false;
    targetPath = path.join(rootResolved, 'index.html');
    if (!fs.existsSync(targetPath)) return false;
  }

  const ext = path.extname(targetPath).toLowerCase();
  const contentType = STATIC_MIME_TYPES[ext] || 'application/octet-stream';
  const stat = fs.statSync(targetPath);
  const cacheControl =
    cleanRel.startsWith('assets/') || cleanRel.startsWith('fonts/')
      ? 'public, max-age=31536000, immutable'
      : 'no-cache';

  res.writeHead(200, {
    'Content-Type': contentType,
    'Content-Length': String(stat.size),
    'Cache-Control': cacheControl,
  });
  if (req.method === 'HEAD') {
    res.end();
    return true;
  }
  const stream = fs.createReadStream(targetPath);
  stream.on('error', () => {
    try {
      if (!res.headersSent) {
        res.writeHead(500);
        res.end();
      } else {
        res.destroy();
      }
    } catch {}
  });
  stream.pipe(res);
  return true;
}

function getLanUrls(port) {
  const urls = [];
  try {
    const ifaces = os.networkInterfaces();
    for (const entries of Object.values(ifaces)) {
      for (const info of entries || []) {
        if (!info || info.internal || info.family !== 'IPv4') continue;
        urls.push(`http://${info.address}:${port}`);
      }
    }
  } catch {}
  return [...new Set(urls)];
}

const DEFAULT_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

const ALLOWED_ARTWORK_HOSTS = [
  '.music.126.net',
  'music.126.net',
  '.gtimg.cn',
  '.qq.com',
  '.qpic.cn',
  '.mzstatic.com',
  '.apple.com',
  '.kugou.com',
  'kugou.com',
  '.kgimg.com',
  'kgimg.com',
];

let workerProc = null;
let macWorker = null;
let latestState = {
  connected: false,
  hasSession: false,
  serverTimeMs: Date.now(),
};
let latestCoverDataUrl = null;
let lastTrackKey = '';
let cmdSeq = 0;
const pendingCmdAcks = new Map();

const sseClients = new Set();

// Short-lived cache & in-flight coalescing map for resolved audio stream URLs
const streamUrlCache = new Map();
const inFlightStreamResolves = new Map();
const streamKeyGeneration = new Map();
const platformSessionEpoch = { netease: 0, qq: 0, kugou: 0 };
// Short-lived verified account cache
let accountStatusCache = {
  netease: null,
  qq: null,
  kugou: null,
  neteaseCookieRef: null,
  qqCookieRef: null,
  kugouCredRef: null,
};

const platformSync = createPlatformSyncCoordinator({
  netease: {
    fetchSnapshot: async (scope) => {
      const settings = loadSettings();
      return fetchNeteaseUserLibraryOverview(scope.accountKey, settings.neteaseCookie, 5000);
    },
    setFavorite: async ({ desired, origin, scope, snapshot }) => {
      const settings = loadSettings();
      return setNeteaseTrackLiked(
        origin.songId,
        desired,
        scope.accountKey,
        settings.neteaseCookie,
        snapshot?.likedContainerId || ''
      );
    },
  },
  qq: {
    fetchSnapshot: async (scope) => {
      const settings = loadSettings();
      const prevSnap = platformSync.getSnapshot('qq');
      const fallbackLikedDisstid =
        prevSnap && prevSnap.accountKey && prevSnap.accountKey === scope?.accountKey
          ? String(prevSnap.likedContainerId || '').trim()
          : '';
      return fetchQqUserLibraryOverview(settings.qqCookie, 5000, fallbackLikedDisstid);
    },
    setFavorite: async ({ track, desired, snapshot }) => {
      const settings = loadSettings();
      return setQqSongFavorite(track, desired, settings.qqCookie, snapshot?.likedDirId || 201);
    },
  },
  kugou: {
    fetchSnapshot: async () => {
      const sess = getKugouSessionFromSettings();
      const payload = await fetchKugouUserLibraryOverview(sess);
      return {
        likedContainerId: payload.likedGlobalCollectionId || null,
        likedDirId: payload.likedListId,
        likedListVer: payload.likedListVer,
        likedTracks: payload.likedTracks,
        createdPlaylists: payload.createdPlaylists,
        collectedPlaylists: payload.collectedPlaylists,
        likedSongKeys: payload.likedTracks.map((t) => `kugou:hash:${String(t.rawId || '').toLowerCase()}`),
        kugouFileIdByHash: payload.kugouFileIdByHash,
        coverage: payload.coverage,
      };
    },
    setFavorite: async ({ track, desired, origin, snapshot }) => {
      const sess = getKugouSessionFromSettings();
      let resolvedListId = snapshot?.likedDirId || 2;
      let resolvedFileId = snapshot?.kugouFileIdByHash?.[origin.songId.toLowerCase()] || track?.kugouFileId || '';
      if (!desired && !(Number(resolvedFileId) > 0)) {
        try {
          const fresh = await fetchKugouUserLibraryOverview(sess);
          if (fresh.likedListId > 0) resolvedListId = fresh.likedListId;
          resolvedFileId = fresh.kugouFileIdByHash?.[origin.songId.toLowerCase()] || resolvedFileId;
        } catch {}
      }
      return setKugouSongFavorite(sess, {
        track,
        like: desired,
        likedListId: resolvedListId,
        likedFileIdHint: resolvedFileId,
      });
    },
  },
});

function syncAccountScopesFromStatuses(statuses) {
  platformSync.updateAccount(
    'netease',
    statuses?.netease?.loggedIn && statuses.netease.uid ? String(statuses.netease.uid) : ''
  );
  platformSync.updateAccount(
    'qq',
    statuses?.qq?.loggedIn && statuses.qq.uin ? String(statuses.qq.uin) : ''
  );
  platformSync.updateAccount(
    'kugou',
    statuses?.kugou?.loggedIn && statuses.kugou.userid ? String(statuses.kugou.userid) : ''
  );
}

function sendJson(res, status, data) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(data));
}

function projectLatestState() {
  if (!latestState.hasSession || !latestState.isPlaying || !latestState.serverTimeMs) {
    return latestState;
  }
  const nowMs = Date.now();
  const dt = Math.max(0, Math.min(3600, (nowMs - latestState.serverTimeMs) * 0.001));
  const dur = Number(latestState.durationSec) || 0;
  const rawProjected = (Number(latestState.positionSec) || 0) + dt;
  const positionSec = dur > 0 ? Math.min(dur, rawProjected) : rawProjected;
  return {
    ...latestState,
    positionSec: Number(positionSec.toFixed(4)),
    serverTimeMs: nowMs,
  };
}

function broadcastState(state) {
  const payload = `data: ${JSON.stringify(state)}\n\n`;
  for (const res of sseClients) {
    try {
      res.write(payload);
    } catch {
      sseClients.delete(res);
    }
  }
}

function handleWorkerSnapshot(msg) {
  if (!msg || typeof msg !== 'object') return;
  if (msg.hasSession) {
    const norm = normalizeTrackQuery(msg.title, msg.artist, msg.album);
    msg.cleanTitle = norm.title;
    msg.cleanArtist = norm.artist;
    msg.cleanAlbum = norm.album;

    if (msg.coverChanged || msg.trackKey !== lastTrackKey) {
      lastTrackKey = msg.trackKey;
      latestCoverDataUrl = msg.coverDataUrl || null;
    }
    const outgoing = { ...msg };
    if (!msg.coverChanged) {
      delete outgoing.coverDataUrl;
    }
    latestState = { ...msg, coverDataUrl: latestCoverDataUrl };
    broadcastState(outgoing);
  } else {
    lastTrackKey = '';
    latestCoverDataUrl = null;
    latestState = msg;
    broadcastState(msg);
  }
}

function startSmtcWorker() {
  if (process.platform === 'darwin') {
    if (macWorker) return;
    console.log('[bridge] Starting native macOS Music.app sync worker (osascript)...');
    macWorker = createMacOsMusicWorker({
      onSnapshot: handleWorkerSnapshot,
      onError: (errMsg) => {
        console.warn('[macos-music-worker]', errMsg);
      },
    });
    return;
  }

  if (process.platform !== 'win32') {
    console.log(`[bridge] Native SMTC/Music.app sync is not enabled on platform "${process.platform}". NetEase/QQ/Lyrics services remain active.`);
    latestState = {
      connected: true,
      hasSession: false,
      serverTimeMs: Date.now(),
    };
    return;
  }

  if (workerProc || isShuttingDown) return;

  console.log('[bridge] Spawning Windows WinRT SMTC worker...');
  const proc = spawn(
    'powershell.exe',
    [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      runtimeWorkerScript,
      '-CmdFile',
      runtimeCmdFile,
      '-CacheDir',
      runtimeDataDir,
    ],
    {
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true,
    }
  );

  workerProc = proc;
  let stdoutBuf = '';

  proc.stdout.setEncoding('utf8');
  proc.stdout.on('data', (chunk) => {
    stdoutBuf += chunk;
    const lines = stdoutBuf.split(/\r?\n/);
    stdoutBuf = lines.pop() || '';

    for (const raw of lines) {
      const trimmed = raw.trim();
      if (!trimmed.startsWith('{')) continue;
      try {
        const msg = JSON.parse(trimmed);
        if (msg.type === 'cmd_ack' && msg.id) {
          const waiter = pendingCmdAcks.get(msg.id);
          if (waiter) {
            clearTimeout(waiter.timer);
            pendingCmdAcks.delete(msg.id);
            waiter.resolve(msg);
          }
          continue;
        }
        if (msg.error) {
          console.error('[smtc-worker] Error:', msg.error);
          continue;
        }

        handleWorkerSnapshot(msg);
      } catch {
        // ignore non-json log line
      }
    }
  });

  proc.stderr.setEncoding('utf8');
  proc.stderr.on('data', (err) => {
    const s = err.trim();
    if (s) console.warn('[smtc-worker stderr]', s);
  });

  proc.on('exit', (code) => {
    for (const [id, waiter] of pendingCmdAcks.entries()) {
      clearTimeout(waiter.timer);
      waiter.resolve({ ok: false, method: 'none', reason: 'WORKER_EXITED' });
      pendingCmdAcks.delete(id);
    }
    workerProc = null;
    if (isShuttingDown) return;
    console.warn(`[bridge] SMTC worker exited (code=${code}), restarting in 2s...`);
    workerRestartTimer = setTimeout(startSmtcWorker, 2000);
  });
}

function sendControlAsync(payload = {}) {
  const action = String(payload.action || '').trim();
  if (!action) {
    return Promise.resolve({ ok: false, method: 'none', reason: 'MISSING_ACTION' });
  }
  if (macWorker) {
    return macWorker.sendControl(payload);
  }
  if (!workerProc) {
    return Promise.resolve({ ok: false, method: 'none', reason: 'WORKER_OFFLINE' });
  }
  const id = `cmd-${++cmdSeq}-${Date.now()}`;
  const msg = {
    id,
    action,
    ...(typeof payload.positionSec === 'number' ? { positionSec: Math.max(0, payload.positionSec) } : {}),
    ...(typeof payload.volume === 'number' ? { volume: Math.max(0, Math.min(1, payload.volume)) } : {}),
    ...(typeof payload.muted === 'boolean' ? { muted: payload.muted } : {}),
    ...(typeof payload.shuffle === 'boolean' ? { shuffle: payload.shuffle } : {}),
    ...(typeof payload.repeatMode === 'string' ? { repeatMode: payload.repeatMode } : {}),
    ...(Array.isArray(payload.titles) ? { titles: payload.titles } : {}),
    ...(Array.isArray(payload.albums) ? { albums: payload.albums } : {}),
    ...(typeof payload.maxWaitMs === 'number' ? { maxWaitMs: payload.maxWaitMs } : {}),
  };

  const timeoutMs =
    action === 'play_track' ? Math.max(5500, Number(payload.maxWaitMs || 4200) + 2200) : 4500;

  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      pendingCmdAcks.delete(id);
      resolve({ ok: false, method: 'none', reason: 'TIMEOUT' });
    }, timeoutMs);

    pendingCmdAcks.set(id, { resolve, timer });
    try {
      if (workerProc.stdin && !workerProc.stdin.destroyed) {
        workerProc.stdin.write(`${JSON.stringify(msg)}\n`);
      } else {
        fs.appendFileSync(runtimeCmdFile, `${JSON.stringify(msg)}\n`, 'utf8');
      }
    } catch (err) {
      clearTimeout(timer);
      pendingCmdAcks.delete(id);
      resolve({ ok: false, method: 'none', reason: err?.message || 'WRITE_FAILED' });
    }
  });
}

function invalidatePlatformSession(platform) {
  if (!platform) return;
  if (Object.prototype.hasOwnProperty.call(platformSessionEpoch, platform)) {
    platformSessionEpoch[platform] += 1;
  }
  if (SYNC_PLATFORMS.includes(platform)) {
    platformSync.updateAccount(platform, '');
  }
  // Clear stream cache across platforms because cross-source fallbacks can also depend on account state
  streamUrlCache.clear();
  inFlightStreamResolves.clear();
  streamKeyGeneration.clear();
}

function readJsonBody(req, maxBytes = 262144) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let totalBytes = 0;
    let settled = false;
    req.on('data', (chunk) => {
      if (settled) return;
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      totalBytes += buf.length;
      if (totalBytes > maxBytes) {
        settled = true;
        const err = new Error('Payload too large');
        err.statusCode = 413;
        req.pause();
        reject(err);
        return;
      }
      chunks.push(buf);
    });
    req.on('end', () => {
      if (settled) return;
      settled = true;
      const rawText = Buffer.concat(chunks).toString('utf8').trim();
      if (!rawText) {
        resolve({});
        return;
      }
      try {
        resolve(JSON.parse(rawText));
      } catch {
        const err = new Error('Invalid JSON payload');
        err.statusCode = 400;
        reject(err);
      }
    });
    req.on('error', (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
  });
}

async function getAccountStatuses(forceRefresh = false) {
  const settings = loadSettings();
  const tasks = [];
  const kugouCredRef = `${settings.kugouUserId || ''}|${settings.kugouToken || ''}|${settings.kugouDfid || ''}`;

  const needNe =
    forceRefresh || !accountStatusCache.netease || accountStatusCache.neteaseCookieRef !== settings.neteaseCookie;
  const needQq =
    forceRefresh || !accountStatusCache.qq || accountStatusCache.qqCookieRef !== settings.qqCookie;
  const needKg =
    forceRefresh || !accountStatusCache.kugou || accountStatusCache.kugouCredRef !== kugouCredRef;

  if (needNe) {
    tasks.push(
      verifyNeteaseAccount(settings.neteaseCookie)
        .then((info) => {
          accountStatusCache.netease = info;
          accountStatusCache.neteaseCookieRef = settings.neteaseCookie;
        })
        .catch((err) => {
          accountStatusCache.netease = {
            loggedIn: false,
            uid: 0,
            nickname: '',
            avatarUrl: '',
            isVip: false,
            vipLabel: '',
            message: err.message || '网易云账号验证失败',
          };
          accountStatusCache.neteaseCookieRef = settings.neteaseCookie;
        })
    );
  }

  if (needQq) {
    tasks.push(
      verifyQqAccount(settings.qqCookie)
        .then((info) => {
          accountStatusCache.qq = info;
          accountStatusCache.qqCookieRef = settings.qqCookie;
        })
        .catch((err) => {
          accountStatusCache.qq = {
            loggedIn: false,
            uin: '',
            nickname: '',
            avatarUrl: '',
            hasKey: false,
            message: err.message || 'QQ 音乐账号验证失败',
          };
          accountStatusCache.qqCookieRef = settings.qqCookie;
        })
    );
  }

  if (needKg) {
    tasks.push(
      verifyKugouAccount(getKugouSessionFromSettings(settings))
        .then((info) => {
          accountStatusCache.kugou = info;
          accountStatusCache.kugouCredRef = kugouCredRef;
        })
        .catch((err) => {
          accountStatusCache.kugou = {
            loggedIn: false,
            userid: '',
            nickname: '',
            avatarUrl: '',
            isVip: false,
            vipLabel: '未登录',
            message: err.message || '酷狗概念版账号验证失败',
          };
          accountStatusCache.kugouCredRef = kugouCredRef;
        })
    );
  }

  if (tasks.length) await Promise.all(tasks);
  const statuses = {
    netease: accountStatusCache.netease,
    qq: accountStatusCache.qq,
    kugou: accountStatusCache.kugou,
  };
  syncAccountScopesFromStatuses(statuses);
  return statuses;
}

export async function resolveCachedStream(
  backend,
  id,
  mediaMid = '',
  forceRefresh = false,
  extraOpts = {},
  resolverOverride = null
) {
  const settings = loadSettings();
  const epochAtStart = platformSessionEpoch[backend] || 0;
  const quality =
    backend === 'qq'
      ? settings.qqQuality
      : backend === 'kugou'
        ? settings.kugouQuality || 'flac'
        : settings.neteaseQuality;
  const key = `${backend}|ep:${epochAtStart}|${id}|${mediaMid}|${extraOpts.hqHash || ''}|${extraOpts.sqHash || ''}|${quality}`;
  if (!forceRefresh) {
    const cached = streamUrlCache.get(key);
    if (cached && cached.expiresAt > Date.now()) {
      return cached.stream;
    }
    const existing = inFlightStreamResolves.get(key);
    if (existing) {
      return existing;
    }
  } else {
    streamUrlCache.delete(key);
    inFlightStreamResolves.delete(key);
  }

  const nextGen = forceRefresh
    ? (streamKeyGeneration.get(key) || 0) + 1
    : streamKeyGeneration.get(key) || 0;
  streamKeyGeneration.set(key, nextGen);

  let resolvePromise;
  resolvePromise = (async () => {
    try {
      const stream = resolverOverride
        ? await resolverOverride()
        : backend === 'qq'
          ? await resolveQqStream(id, mediaMid, quality, settings.qqCookie, Number(extraOpts.durationSec || 0))
          : backend === 'kugou'
            ? await resolveKugouStream(id, extraOpts, quality, getKugouSessionFromSettings(settings))
            : await resolveNeteaseStream(id, quality, settings.neteaseCookie);

      // Only populate cache if both platform account session AND per-key refresh generation still match
      if (
        (platformSessionEpoch[backend] || 0) === epochAtStart &&
        (streamKeyGeneration.get(key) || 0) === nextGen
      ) {
        streamUrlCache.set(key, { stream, expiresAt: Date.now() + 8 * 60 * 1000 });
        if (streamUrlCache.size > 60) {
          const oldest = streamUrlCache.keys().next().value;
          if (oldest) streamUrlCache.delete(oldest);
        }
      }
      return stream;
    } finally {
      if (inFlightStreamResolves.get(key) === resolvePromise) {
        inFlightStreamResolves.delete(key);
      }
    }
  })();

  inFlightStreamResolves.set(key, resolvePromise);
  return resolvePromise;
}

function normalizeAppleMusicDeepLink(rawUrl, targetStorefront = 'cn') {
  const sf = VALID_STOREFRONTS.includes(targetStorefront) ? targetStorefront : 'cn';
  try {
    const u = new URL(String(rawUrl || '').trim());
    if (u.protocol !== 'https:' && u.protocol !== 'http:' && u.protocol !== 'music:') return '';
    if (u.hostname.toLowerCase() !== 'music.apple.com') return '';
    // Rewrite /hk/ or /tw/ storefront segment to user's configured storefront (e.g. /cn/) so local Apple Music opens natively
    let pathname = u.pathname || '/';
    pathname = pathname.replace(/^\/(cn|hk|tw|us|jp|gb|sg|kr)\//i, `/${sf}/`);
    const search = u.search ? u.search.replace(/([?&])uo=\d+&?/i, '$1').replace(/[?&]$/, '') : '';
    return `music://music.apple.com${pathname}${search}`;
  } catch {
    return '';
  }
}

const UNOFFICIAL_UPLOAD_TAGS = ['正式版', '完整版', '纯享版', '热播', '抖音', '原版', '高音质', '0.8', '1.2'];

export function scoreTrackCandidate(cand, refTitle, refArtist, refAlbum, refDurSec) {
  const refT = normalizeMatchKey(refTitle);
  const candT = normalizeMatchKey(cand?.title || '');
  if (!refT || !candT) return -1e9;

  if (hasMismatchedEditionTag(refTitle, refAlbum, `${cand?.title || ''} ${cand?.album || ''}`)) {
    return -200;
  }

  const refRawLow = toSimplifiedChinese(String(refTitle || '')).normalize('NFKC').toLowerCase().trim();
  const candRawLow = toSimplifiedChinese(String(cand?.title || '')).normalize('NFKC').toLowerCase().trim();

  let score = 0;
  if (candRawLow === refRawLow) score += 155;
  else if (candT === refT) score += 120;
  else if (candT.includes(refT) || refT.includes(candT)) score += 62;
  else return -100;

  // Penalize unofficial re-uploads like "青花瓷（正式版）" when not in reference
  for (const tag of UNOFFICIAL_UPLOAD_TAGS) {
    if (candRawLow.includes(tag) && !refRawLow.includes(tag)) {
      score -= 65;
    }
  }

  const splitArtists = (s) =>
    toSimplifiedChinese(String(s || ''))
      .toLowerCase()
      .split(/[/,&、，]+/)
      .map((x) => normalizeMatchKey(x))
      .filter((x) => x.length >= 1);

  const refTokens = splitArtists(refArtist);
  const candTokens = splitArtists(cand?.artist || '');
  const refAFull = normalizeMatchKey(refArtist);
  const candAFull = normalizeMatchKey(cand?.artist || '');

  let artistVerified = false;
  if (refTokens.length > 0) {
    // Reference has explicit artist -> candidate MUST corroborate artist, never let title/duration override a different singer!
    if (candTokens.length === 0) {
      return -300;
    }
    if (candAFull === refAFull) {
      score += 125;
      artistVerified = true;
    } else {
      let hits = 0;
      for (const tok of refTokens) {
        if (candTokens.some((c) => c === tok || (tok.length >= 2 && (c.includes(tok) || tok.includes(c))))) {
          hits += 1;
        }
      }
      if (hits > 0) {
        const extraArtists = Math.max(0, candTokens.length - refTokens.length);
        score += 70 + Math.min(25, hits * 10) - extraArtists * 40;
        artistVerified = true;
      } else {
        // Explicit artist conflict: hard veto so same-title + same-duration different artist NEVER auto-substitutes
        return -300;
      }
    }
    // Slight penalty for spammy artist spoofing like "周杰伦."
    if (/\.\s*($|\/)/.test(String(cand?.artist || ''))) {
      score -= 45;
    }
  }

  const candDur = Number(cand?.durationSec || 0);
  if (refDurSec > 20 && candDur > 20) {
    const diff = Math.abs(candDur - refDurSec);
    if (diff <= 3) score += 50;
    else if (diff <= 7) score += 25;
    else if (diff <= 14) score += 5;
    else if (diff > 25) score -= 60;
  }

  const refAlb = normalizeMatchKey(refAlbum);
  const candAlb = normalizeMatchKey(cand?.album || '');
  let albumVerified = false;
  if (refAlb && candAlb) {
    if (candAlb === refAlb) {
      score += 45;
      albumVerified = true;
    } else if (candAlb.includes(refAlb) || refAlb.includes(candAlb)) {
      score += 25;
      albumVerified = true;
    }
  }

  // Missing artist identity: unless album explicitly corroborates the recording, keep score below automatic threshold (120)
  if (!artistVerified && !albumVerified) {
    return Math.min(score, 95);
  }

  return score;
}

async function resolveCrossPlatformFallback({
  title,
  artist,
  album = '',
  durationSec = 0,
  excludeBackend = '',
  excludeBackends = [],
}) {
  const cleanTitle = toSimplifiedChinese(String(title || '').trim());
  const cleanArtist = toSimplifiedChinese(String(artist || '').trim());
  if (!cleanTitle) return null;

  const settings = loadSettings();
  const kgSess = getKugouSessionFromSettings(settings);
  const query = cleanArtist ? `${cleanTitle} ${cleanArtist.split(/[/,&、，]/)[0].trim()}` : cleanTitle;

  const excluded = new Set(
    [excludeBackend, ...(Array.isArray(excludeBackends) ? excludeBackends : [])]
      .map((b) => String(b || '').trim().toLowerCase())
      .filter(Boolean)
  );
  const targetBackends = ['qq', 'kugou', 'netease'].filter((b) => !excluded.has(b));
  if (!targetBackends.length) return null;

  const searchResults = await Promise.allSettled(
    targetBackends.map(async (target) => {
      const searched =
        target === 'qq'
          ? await searchQqCatalog(query, settings.qqCookie)
          : target === 'kugou'
            ? await searchKugouCatalog(query, kgSess, 12)
            : await searchNeteaseCatalog(query, settings.neteaseCookie);
      return (searched?.songs || []).map((song) => ({
        target,
        song,
        score: scoreTrackCandidate(song, cleanTitle, cleanArtist, album, durationSec),
      }));
    })
  );

  // Rank candidates globally across all target platforms so genuine official studio versions beat pirate covers!
  const ranked = searchResults
    .flatMap((r) => (r.status === 'fulfilled' ? r.value : []))
    .filter((x) => x.score >= 120)
    .sort((a, b) => b.score - a.score)
    .slice(0, 8);

  let bestTrialFallback = null;

  for (const { target, song } of ranked) {
    try {
      const extraOpts =
        target === 'kugou'
          ? {
              hqHash: song.kugouHqHash || '',
              sqHash: song.kugouSqHash || '',
              albumId: song.kugouAlbumId || song.albumId || '',
              albumAudioId: song.kugouAlbumAudioId || '',
              durationSec: Number(song.durationSec || durationSec || 0),
            }
          : { durationSec: Number(song.durationSec || durationSec || 0) };
      const stream = await resolveCachedStream(target, song.rawId, song.mediaMid || '', false, extraOpts);
      if (stream?.url) {
        const payload = {
          backend: target,
          id: song.rawId,
          mediaMid: song.mediaMid || '',
          hqHash: extraOpts.hqHash || '',
          sqHash: extraOpts.sqHash || '',
          albumId: extraOpts.albumId || '',
          albumAudioId: extraOpts.albumAudioId || '',
          matchedTitle: song.title,
          matchedArtist: song.artist,
          matchedAlbum: song.album || '',
          matchedDurationSec: Number(song.durationSec || 0) || 0,
          matchedQqSongId: song.qqSongId || '',
          stream,
        };
        if (!stream.isTrial) {
          return payload;
        }
        if (!bestTrialFallback) {
          bestTrialFallback = payload;
        }
      }
    } catch {
      // try next globally ranked candidate
    }
  }

  return bestTrialFallback;
}

async function fetchItunesEntity(query, country, entity, limit = 20) {
  const params = new URLSearchParams({
    term: query,
    media: 'music',
    entity,
    limit: String(limit),
    country,
  });
  if (['cn', 'hk', 'tw', 'sg'].includes(country)) {
    params.set('lang', 'zh_cn');
  }
  const url = `https://itunes.apple.com/search?${params.toString()}`;
  const resp = await fetch(url, {
    headers: { 'User-Agent': DEFAULT_UA, Accept: 'application/json' },
    signal: AbortSignal.timeout(7000),
  });
  if (!resp.ok) throw new Error(`iTunes Search HTTP ${resp.status}`);
  const data = await resp.json();
  return Array.isArray(data?.results) ? data.results : [];
}

async function lookupItunesLocalizedMeta(trackId, storefront = 'us') {
  const id = String(trackId || '').replace(/^am:/i, '').trim();
  if (!/^\d+$/.test(id)) return null;
  const sf = VALID_STOREFRONTS.includes(storefront) ? storefront : 'us';
  try {
    const resp = await fetch(
      `https://itunes.apple.com/lookup?id=${encodeURIComponent(id)}&country=${encodeURIComponent(sf)}`,
      {
        headers: { 'User-Agent': DEFAULT_UA, Accept: 'application/json' },
        signal: AbortSignal.timeout(1800),
      }
    );
    if (!resp.ok) return null;
    const data = await resp.json();
    const item = data?.results?.[0];
    if (!item) return null;
    return {
      title: String(item.trackName || '').trim(),
      album: String(item.collectionName || '').trim(),
      trackViewUrl: String(item.trackViewUrl || item.collectionViewUrl || '').trim(),
    };
  } catch {
    return null;
  }
}

async function searchItunesCatalog(query, storefront = 'cn') {
  const q = String(query || '').trim();
  if (!q) return { songs: [], playlists: [], albums: [], artists: [] };
  const sf = VALID_STOREFRONTS.includes(storefront) ? storefront : 'cn';
  const hasCjk = /[\u3400-\u9fff]/u.test(q);

  // Apple retired iTunes Search under country=cn, and US storefront indexes many Chinese tracks under English titles.
  // For Chinese queries, search hk -> tw first so genuine official Apple Music tracks & universal trackIds are found,
  // while rewriting music:// deep links to the user's configured storefront (e.g., us / cn).
  const regionChain =
    sf === 'cn' || (hasCjk && (sf === 'us' || sf === 'gb'))
      ? ['hk', 'tw', ...(sf !== 'cn' ? [sf] : []), 'us'].filter((v, i, a) => a.indexOf(v) === i)
      : [sf, ...(sf !== 'hk' ? ['hk'] : []), ...(sf !== 'us' ? ['us'] : [])];

  let songResults = [];
  let albumResults = [];
  let matchedRegion = sf;

  for (const region of regionChain) {
    try {
      const [sRes, aRes] = await Promise.all([
        fetchItunesEntity(q, region, 'song', 20),
        fetchItunesEntity(q, region, 'album', 8).catch(() => []),
      ]);
      if (sRes.length > 0 || aRes.length > 0) {
        songResults = sRes;
        albumResults = aRes;
        matchedRegion = region;
        break;
      }
    } catch {
      // try next storefront region
    }
  }

  const songs = songResults
    .filter((r) => r?.kind === 'song' && r?.trackId)
    .map((r) => {
      const viewUrl = String(r.trackViewUrl || r.collectionViewUrl || '').trim();
      const appleMusicUrl = normalizeAppleMusicDeepLink(viewUrl, sf);
      return {
        id: `am:${r.trackId}`,
        rawId: String(r.trackId),
        backend: 'itunes',
        title: String(r.trackName || ''),
        artist: String(r.artistName || ''),
        album: String(r.collectionName || ''),
        durationSec: Math.round((Number(r.trackTimeMillis) || 0) / 1000),
        artworkUrl: String(r.artworkUrl100 || '').replace(/100x100bb/i, '500x500bb'),
        previewUrl: String(r.previewUrl || ''),
        appleMusicUrl,
        trackViewUrl: viewUrl,
        traits: ['lossless'],
      };
    });

  const albums = albumResults
    .filter((r) => r?.collectionId && r?.collectionName)
    .map((r) => {
      const viewUrl = String(r.collectionViewUrl || '').trim();
      return {
        id: String(r.collectionId),
        kind: 'am-album',
        backend: 'itunes',
        title: String(r.collectionName || ''),
        subtitle: String(r.artistName || 'Apple Music'),
        badge: `Apple Music · ${matchedRegion.toUpperCase()}`,
        artworkUrl: String(r.artworkUrl100 || '').replace(/100x100bb/i, '500x500bb'),
        appleMusicUrl: normalizeAppleMusicDeepLink(viewUrl, sf),
      };
    });

  return { songs, playlists: [], albums, artists: [] };
}

function interleaveArrays(lists, maxTotal = 36) {
  const out = [];
  const maxLen = Math.max(0, ...lists.map((l) => l.length));
  for (let i = 0; i < maxLen && out.length < maxTotal; i++) {
    for (const list of lists) {
      if (i < list.length && out.length < maxTotal) {
        out.push(list[i]);
      }
    }
  }
  return out;
}

function launchAppleMusicDesktopUri(rawUrl, targetStorefront = 'cn') {
  const safeUri = normalizeAppleMusicDeepLink(rawUrl, targetStorefront);
  if (!safeUri) {
    return Promise.resolve({ ok: false, error: '无效的 Apple Music 链接' });
  }
  return new Promise((resolve) => {
    const onDone = (err) => {
      if (err) {
        resolve({ ok: false, error: err.message || '唤起 Apple Music 客户端失败', uri: safeUri });
      } else {
        resolve({ ok: true, uri: safeUri });
      }
    };
    if (process.platform === 'darwin') {
      execFile('open', [safeUri], onDone);
    } else if (process.platform === 'win32') {
      execFile('rundll32.exe', ['url.dll,FileProtocolHandler', safeUri], { windowsHide: true }, onDone);
    } else {
      execFile('xdg-open', [safeUri], onDone);
    }
  });
}

function isAllowedArtworkUrl(rawUrl) {
  try {
    const u = new URL(rawUrl);
    if (u.protocol !== 'https:' && u.protocol !== 'http:') return false;
    const host = u.hostname.toLowerCase();
    return ALLOWED_ARTWORK_HOSTS.some((suffix) =>
      suffix.startsWith('.') ? host.endsWith(suffix) : host === suffix
    );
  } catch {
    return false;
  }
}

function isAllowedCorsOrigin(origin) {
  if (!origin) return false;
  try {
    const u = new URL(origin);
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return false;
    const h = u.hostname.toLowerCase();
    if (h === 'localhost' || h === '127.0.0.1' || h === '::1' || h === '[::1]') return true;
    if (LAN_ENABLED && (/^192\.168\.\d+\.\d+$/.test(h) || /^10\.\d+\.\d+\.\d+$/.test(h) || /^172\.(1[6-9]|2\d|3[0-1])\.\d+\.\d+$/.test(h))) {
      return true;
    }
    return false;
  } catch {
    return false;
  }
}

const server = http.createServer(async (req, res) => {
  const reqOrigin = String(req.headers.origin || '').trim();
  const originAllowed = isAllowedCorsOrigin(reqOrigin);
  if (originAllowed) {
    res.setHeader('Access-Control-Allow-Origin', reqOrigin);
    res.setHeader('Vary', 'Origin');
  }
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Range');
  res.setHeader('Access-Control-Expose-Headers', 'Content-Range, Accept-Ranges, Content-Length');

  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    res.end();
    return;
  }

  // Block cross-site CSRF writes (simple POSTs from arbitrary third-party web pages)
  const secFetchSite = String(req.headers['sec-fetch-site'] || '').trim().toLowerCase();
  if (
    req.method !== 'GET' &&
    req.method !== 'HEAD' &&
    ((reqOrigin && !originAllowed) || secFetchSite === 'cross-site')
  ) {
    sendJson(res, 403, { ok: false, error: 'Forbidden cross-site request' });
    return;
  }

  const url = new URL(req.url || '/', `http://127.0.0.1:${runtimePort}`);
  const pathname = url.pathname;

  try {
    /* ==================== Health & SMTC ==================== */

    if (pathname === '/api/health') {
      sendJson(res, 200, {
        ok: true,
        platform: process.platform,
        smtcRunning: Boolean(workerProc || macWorker),
        hasSession: Boolean(latestState.hasSession),
        isAppleMusic: Boolean(latestState.isAppleMusic),
        lanUrls: getLanUrls(runtimePort),
      });
      return;
    }

    if (pathname === '/api/smtc/state') {
      sendJson(res, 200, projectLatestState());
      return;
    }

    if (pathname === '/api/smtc/stream') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache, no-transform',
        Connection: 'keep-alive',
      });
      res.write(`data: ${JSON.stringify(projectLatestState())}\n\n`);
      sseClients.add(res);
      req.on('close', () => {
        sseClients.delete(res);
      });
      return;
    }

    if (pathname === '/api/smtc/control' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const ack = await sendControlAsync(body);
      sendJson(res, 200, {
        ok: Boolean(ack?.ok),
        method: ack?.method || 'none',
        reason: ack?.reason || '',
        detail: ack?.detail || '',
        volume: ack?.volume ?? null,
        muted: Boolean(ack?.muted),
      });
      return;
    }

    /* ==================== Local Favorites, Recent History & Cloud Like Sync ==================== */

    if (pathname === '/api/library/state' && req.method === 'GET') {
      const lib = loadLibraryState();
      const settings = loadSettings();
      const accounts = await getAccountStatuses(false);
      let neteaseLikedIds = [];
      if (accounts.netease?.loggedIn && accounts.netease.uid) {
        neteaseLikedIds = await fetchNeteaseLikedIds(accounts.netease.uid, settings.neteaseCookie);
      }
      sendJson(res, 200, {
        ok: true,
        favorites: lib.favorites,
        recent: lib.recent,
        starredKeys: lib.starredKeys || [],
        neteaseLikedIds,
      });
      return;
    }

    // 仅改变本机资料库归属（+ / ✓），绝不改动平台红心或星标
    if (pathname === '/api/library/membership' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const inLibrary = Boolean(body.inLibrary);
      const { state, track } = setLocalLibraryTrack(body.track, inLibrary);
      if (!track) {
        sendJson(res, 400, { ok: false, error: 'Missing track metadata' });
        return;
      }
      sendJson(res, 200, {
        ok: true,
        inLibrary,
        favorites: state.favorites,
        starredKeys: state.starredKeys || [],
      });
      return;
    }

    // 仅改变星标喜欢（★）并按来源平台同步远端红心（网易云 / QQ / 酷狗三端统一协调器），绝不强行增删本机资料库
    if (pathname === '/api/library/star' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const liked = Boolean(body.liked);
      const { state, track } = setStarredTrack(body.track, liked);
      if (!track) {
        sendJson(res, 400, { ok: false, error: 'Missing track metadata' });
        return;
      }

      let cloudSynced = false;
      let cloudMessage = '';
      const settings = loadSettings();
      const origin = normalizeStrictOrigin(track);

      if (origin && SYNC_PLATFORMS.includes(origin.platform)) {
        const syncEnabled =
          origin.platform === 'netease'
            ? settings.favoriteSyncNetease !== false
            : origin.platform === 'qq'
              ? settings.favoriteSyncQq !== false
              : settings.favoriteSyncKugou !== false;

        if (syncEnabled) {
          await getAccountStatuses(false);
          const syncRes = await platformSync.syncFavorite(track, liked).catch((err) => ({
            ok: false,
            synced: false,
            message: err?.message || '同步失败',
          }));
          cloudSynced = Boolean(syncRes?.synced);
          cloudMessage = syncRes?.message || '';
        } else {
          cloudMessage = liked ? '已在本机标记星标（已关闭该平台自动同步）' : '已在本机取消星标';
        }
      } else if (track.backend === 'smtc') {
        const smtcRes = await sendControlAsync({ action: 'favorite' }).catch(() => ({ ok: false }));
        if (smtcRes?.ok) {
          cloudSynced = true;
          cloudMessage = liked ? '已点亮星标并同步至 Apple Music' : '已取消星标';
        }
      }

      sendJson(res, 200, {
        ok: true,
        liked,
        cloudSynced,
        cloudMessage,
        starredKeys: state.starredKeys || [],
        platforms: platformSync.getStateSummary(),
      });
      return;
    }

    if (pathname === '/api/library/favorite' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const liked = Boolean(body.liked);
      const { state, track } = setFavoriteTrack(body.track, liked);
      if (!track) {
        sendJson(res, 400, { ok: false, error: 'Missing track metadata' });
        return;
      }

      let cloudSynced = false;
      let cloudMessage = '';
      const settings = loadSettings();
      const origin = normalizeStrictOrigin(track);

      if (origin && SYNC_PLATFORMS.includes(origin.platform)) {
        const syncEnabled =
          origin.platform === 'netease'
            ? settings.favoriteSyncNetease !== false
            : origin.platform === 'qq'
              ? settings.favoriteSyncQq !== false
              : settings.favoriteSyncKugou !== false;
        if (syncEnabled) {
          await getAccountStatuses(false);
          const syncRes = await platformSync.syncFavorite(track, liked).catch((err) => ({
            ok: false,
            synced: false,
            message: err?.message || '同步失败',
          }));
          cloudSynced = Boolean(syncRes?.synced);
          cloudMessage = syncRes?.message || '';
        }
      } else if (track.backend === 'smtc') {
        const smtcRes = await sendControlAsync({ action: 'favorite' }).catch(() => ({ ok: false }));
        if (smtcRes?.ok) {
          cloudSynced = true;
          cloudMessage = liked ? '已收藏至本地并同步至 Apple Music' : '已取消收藏';
        }
      }

      sendJson(res, 200, {
        ok: true,
        liked,
        cloudSynced,
        cloudMessage,
        favorites: state.favorites,
        starredKeys: state.starredKeys || [],
        platforms: platformSync.getStateSummary(),
      });
      return;
    }

    if (pathname === '/api/library/platforms' && req.method === 'GET') {
      await getAccountStatuses(false);
      sendJson(res, 200, {
        ok: true,
        platforms: platformSync.getStateSummary(),
        favoriteSync: getPublicSettings().favoriteSync,
      });
      return;
    }

    if (pathname === '/api/library/platforms/refresh' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const platform = String(body?.platform || '').trim().toLowerCase();
      const force = Boolean(body?.force);
      await getAccountStatuses(false);
      if (platform && SYNC_PLATFORMS.includes(platform)) {
        await platformSync.refreshPlatform(platform, { force });
      } else {
        await platformSync.refreshAllLoggedIn({ force });
      }
      sendJson(res, 200, {
        ok: true,
        platforms: platformSync.getStateSummary(),
        favoriteSync: getPublicSettings().favoriteSync,
      });
      return;
    }

    if (pathname === '/api/library/recent' && req.method === 'POST') {
      const body = await readJsonBody(req, 1024 * 1024);
      const state = recordRecentTrack(body.track);
      sendJson(res, 200, {
        ok: true,
        recent: state.recent,
      });
      return;
    }

    if (pathname === '/api/library/export' && req.method === 'GET') {
      const bundle = exportLibraryBundle();
      if (url.searchParams.get('download') === '1') {
        const dateStr = new Date().toISOString().slice(0, 10);
        res.writeHead(200, {
          'Content-Type': 'application/json; charset=utf-8',
          'Content-Disposition': `attachment; filename="am-lyric-library-backup-${dateStr}.json"`,
        });
        res.end(JSON.stringify(bundle, null, 2));
        return;
      }
      sendJson(res, 200, bundle);
      return;
    }

    if (pathname === '/api/library/import' && req.method === 'POST') {
      const body = await readJsonBody(req, 16 * 1024 * 1024);
      const bundle = body?.bundle && typeof body.bundle === 'object' ? body.bundle : body;
      const mode = body?.mode === 'replace' ? 'replace' : 'merge';
      const result = importLibraryBundle(bundle, mode);
      if (!result.ok) {
        sendJson(res, 400, result);
        return;
      }
      sendJson(res, 200, {
        ok: true,
        mode: result.mode,
        addedFavorites: result.addedFavorites,
        addedRecent: result.addedRecent,
        totalFavorites: result.totalFavorites,
        totalRecent: result.totalRecent,
        favorites: result.state.favorites,
        recent: result.state.recent,
      });
      return;
    }

    /* ==================== Settings & Accounts ==================== */

    if (pathname === '/api/settings' && req.method === 'GET') {
      sendJson(res, 200, {
        settings: getPublicSettings(),
        lyricSourcePrefs: LYRIC_SOURCE_PREFS,
        storefronts: VALID_STOREFRONTS,
      });
      return;
    }

    if (pathname === '/api/settings' && req.method === 'POST') {
      const body = await readJsonBody(req);
      saveSettings(body);
      sendJson(res, 200, {
        ok: true,
        settings: getPublicSettings(),
      });
      return;
    }

    if (pathname === '/api/account/status' && req.method === 'GET') {
      const force = url.searchParams.get('force') === '1';
      const accounts = await getAccountStatuses(force);
      sendJson(res, 200, {
        settings: getPublicSettings(),
        accounts,
      });
      return;
    }

    if (pathname === '/api/account/netease/qr/start' && req.method === 'POST') {
      const qr = await startNeteaseQrLogin();
      sendJson(res, 200, { ok: true, ...qr });
      return;
    }

    if (pathname === '/api/account/netease/qr/poll' && req.method === 'GET') {
      const key = url.searchParams.get('key') || '';
      if (!key) {
        sendJson(res, 400, { ok: false, error: 'Missing unikey' });
        return;
      }
      const poll = await pollNeteaseQrLogin(key);
      let account = null;
      if (poll.code === 803 && poll.cookie) {
        invalidatePlatformSession('netease');
        saveSettings({ neteaseCookie: poll.cookie });
        const statuses = await getAccountStatuses(true);
        account = statuses.netease;
      }
      sendJson(res, 200, {
        ok: true,
        code: poll.code,
        message: poll.message,
        loggedIn: Boolean(account?.loggedIn),
        account,
      });
      return;
    }

    if (pathname === '/api/account/netease/cookie' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const normalized = normalizeNeteaseCookie(body.cookie || '');
      if (!normalized) {
        sendJson(res, 400, { ok: false, error: '未在粘贴内容中检测到有效的 MUSIC_U Cookie' });
        return;
      }
      const account = await verifyNeteaseAccount(normalized);
      if (account.loggedIn) {
        invalidatePlatformSession('netease');
        saveSettings({ neteaseCookie: normalized });
        accountStatusCache.netease = account;
        accountStatusCache.neteaseCookieRef = normalized;
        syncAccountScopesFromStatuses({
          netease: accountStatusCache.netease,
          qq: accountStatusCache.qq,
          kugou: accountStatusCache.kugou,
        });
      }
      sendJson(res, 200, { ok: account.loggedIn, account, settings: getPublicSettings() });
      return;
    }

    if (pathname === '/api/account/netease/logout' && req.method === 'POST') {
      invalidatePlatformSession('netease');
      saveSettings({ neteaseCookie: '' });
      const statuses = await getAccountStatuses(true);
      sendJson(res, 200, { ok: true, account: statuses.netease, settings: getPublicSettings() });
      return;
    }

    if (pathname === '/api/account/qq/qr/start' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const mode = body.mode === 'wx' ? 'wx' : 'qq';
      const qr = await startQqQrLogin(mode);
      sendJson(res, 200, { ok: true, ...qr });
      return;
    }

    if (pathname === '/api/account/qq/qr/poll' && req.method === 'GET') {
      const key = url.searchParams.get('key') || '';
      if (!key) {
        sendJson(res, 400, { ok: false, error: 'Missing key' });
        return;
      }
      const poll = await pollQqQrLogin(key);
      let account = null;
      if (poll.code === 803 && poll.cookie) {
        invalidatePlatformSession('qq');
        saveSettings({ qqCookie: poll.cookie });
        const statuses = await getAccountStatuses(true);
        account = statuses.qq;
      }
      sendJson(res, 200, {
        ok: true,
        code: poll.code,
        message: poll.message,
        loggedIn: Boolean(account?.loggedIn),
        account,
      });
      return;
    }

    if (pathname === '/api/account/qq/cookie' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const rawCookie = String(body.cookie || '').trim();
      if (!rawCookie) {
        sendJson(res, 400, { ok: false, error: '请粘贴 QQ 音乐网页端 Cookie（需包含 uin 与 qm_keyst）' });
        return;
      }
      const account = await verifyQqAccount(rawCookie);
      if (account.loggedIn) {
        invalidatePlatformSession('qq');
        saveSettings({ qqCookie: rawCookie });
        accountStatusCache.qq = account;
        accountStatusCache.qqCookieRef = rawCookie;
        syncAccountScopesFromStatuses({
          netease: accountStatusCache.netease,
          qq: accountStatusCache.qq,
          kugou: accountStatusCache.kugou,
        });
      }
      sendJson(res, 200, { ok: account.loggedIn, account, settings: getPublicSettings() });
      return;
    }

    if (pathname === '/api/account/qq/logout' && req.method === 'POST') {
      invalidatePlatformSession('qq');
      saveSettings({ qqCookie: '' });
      const statuses = await getAccountStatuses(true);
      sendJson(res, 200, { ok: true, account: statuses.qq, settings: getPublicSettings() });
      return;
    }

    /* ==================== Kugou Concept Account Auth ==================== */

    if (pathname === '/api/account/kugou/qr/start' && req.method === 'POST') {
      const qr = await startKugouQrLogin();
      sendJson(res, 200, qr);
      return;
    }

    if (pathname === '/api/account/kugou/qr/poll' && req.method === 'GET') {
      const key = url.searchParams.get('key') || '';
      if (!key) {
        sendJson(res, 400, { ok: false, error: 'Missing key' });
        return;
      }
      const poll = await pollKugouQrLogin(key);
      let account = null;
      if (poll.code === 803 && poll.session) {
        invalidatePlatformSession('kugou');
        saveSettings({
          kugouToken: poll.session.token,
          kugouUserId: poll.session.userid,
          kugouNickname: poll.session.nickname,
          kugouAvatarUrl: poll.session.avatarUrl,
          ...(poll.session.dfid && poll.session.dfid !== '-' ? { kugouDfid: poll.session.dfid } : {}),
        });
        const statuses = await getAccountStatuses(true);
        account = statuses.kugou;
      }
      sendJson(res, 200, {
        ok: Boolean(poll.ok),
        code: poll.code,
        message: poll.message,
        loggedIn: Boolean(account?.loggedIn),
        account,
      });
      return;
    }

    if (pathname === '/api/account/kugou/cookie' && req.method === 'POST') {
      const body = await readJsonBody(req);
      const parsed = parseManualKugouCredentials(body.cookie || body.credentials || '');
      if (!parsed) {
        sendJson(res, 400, { ok: false, error: '未检测到有效的酷狗概念版凭证（需包含 token 与 userid）' });
        return;
      }
      const verified = await verifyKugouAccount(parsed, { strict: true });
      if (!verified.loggedIn) {
        sendJson(res, 200, { ok: false, account: verified, settings: getPublicSettings() });
        return;
      }
      invalidatePlatformSession('kugou');
      saveSettings({
        kugouToken: parsed.token,
        kugouUserId: parsed.userid,
        kugouNickname: verified.nickname || parsed.nickname,
        kugouAvatarUrl: verified.avatarUrl || parsed.avatarUrl,
        ...(parsed.dfid && parsed.dfid !== '-' ? { kugouDfid: parsed.dfid } : {}),
      });
      accountStatusCache.kugou = verified;
      const latestSettings = loadSettings();
      accountStatusCache.kugouCredRef = `${latestSettings.kugouUserId || ''}|${latestSettings.kugouToken || ''}|${latestSettings.kugouDfid || ''}`;
      syncAccountScopesFromStatuses({
        netease: accountStatusCache.netease,
        qq: accountStatusCache.qq,
        kugou: accountStatusCache.kugou,
      });
      sendJson(res, 200, { ok: true, account: verified, settings: getPublicSettings() });
      return;
    }

    if (pathname === '/api/account/kugou/logout' && req.method === 'POST') {
      invalidatePlatformSession('kugou');
      saveSettings({
        kugouToken: '',
        kugouUserId: '',
        kugouNickname: '',
        kugouAvatarUrl: '',
      });
      const statuses = await getAccountStatuses(true);
      sendJson(res, 200, { ok: true, account: statuses.kugou, settings: getPublicSettings() });
      return;
    }

    /* ==================== Multi-Source Lyrics (v5) ==================== */

    if (pathname === '/api/lyrics') {
      const settings = loadSettings();
      const title = url.searchParams.get('title') || '';
      const artist = url.searchParams.get('artist') || '';
      const album = url.searchParams.get('album') || '';
      const durationSec = parseFloat(url.searchParams.get('duration') || '0') || 0;
      const force = url.searchParams.get('force') === '1';
      const sourcePref = url.searchParams.get('source') || settings.lyricSourcePref || 'auto';
      const storefront = url.searchParams.get('storefront') || settings.storefront || 'cn';
      const trackId = url.searchParams.get('trackId') || '';
      const qqSongId = url.searchParams.get('qqSongId') || '';
      const backfillParam = url.searchParams.get('backfill');
      const autoBackfillTranslation =
        backfillParam == null ? settings.autoBackfillTranslation !== false : backfillParam !== '0';

      const result = await resolveAutoLyrics({
        title,
        artist,
        album,
        durationSec,
        force,
        sourcePref,
        storefront,
        trackId,
        qqSongId,
        autoBackfillTranslation,
      });
      sendJson(res, 200, result);
      return;
    }

    /* ==================== Music Catalog (Home / Playlists / Detail / Search) ==================== */

    if (pathname === '/api/catalog/home') {
      const settings = loadSettings();
      const backend = url.searchParams.get('backend') || (settings.activeBackend === 'qq' ? 'qq' : 'netease');
      if (backend === 'qq') {
        const data = await fetchQqHome(settings.qqCookie);
        sendJson(res, 200, data);
        return;
      }
      const data = await fetchNeteaseHome(settings.neteaseCookie);
      sendJson(res, 200, data);
      return;
    }

    if (pathname === '/api/catalog/playlists') {
      const settings = loadSettings();
      const backend = url.searchParams.get('backend') || 'all';
      const accounts = await getAccountStatuses(false);
      const result = { netease: [], qq: [] };

      const tasks = [];
      if ((backend === 'all' || backend === 'netease') && accounts.netease?.loggedIn && accounts.netease.uid) {
        tasks.push(
          fetchNeteaseUserPlaylists(accounts.netease.uid, settings.neteaseCookie)
            .then((list) => {
              result.netease = list;
            })
            .catch(() => {})
        );
      }
      if ((backend === 'all' || backend === 'qq') && accounts.qq?.loggedIn && settings.qqCookie) {
        tasks.push(
          fetchQqUserPlaylists(settings.qqCookie)
            .then((list) => {
              result.qq = list;
            })
            .catch(() => {})
        );
      }
      await Promise.all(tasks);
      sendJson(res, 200, result);
      return;
    }

    if (pathname === '/api/catalog/detail') {
      const settings = loadSettings();
      const backend = url.searchParams.get('backend') || 'netease';
      const kind = url.searchParams.get('kind') || '';
      const id = url.searchParams.get('id') || '';
      const titleHint = url.searchParams.get('title') || '';
      if (!id && kind !== 'ne-daily') {
        sendJson(res, 400, { error: 'Missing container id' });
        return;
      }
      const detail =
        backend === 'kugou' || kind.startsWith('kg-')
          ? await fetchKugouDetail(kind, id, titleHint, getKugouSessionFromSettings(settings))
          : backend === 'qq' || kind.startsWith('qq-')
            ? await fetchQqDetail(kind, id, titleHint, settings.qqCookie)
            : await fetchNeteaseDetail(kind, id, titleHint, settings.neteaseCookie);
      sendJson(res, 200, detail);
      return;
    }

    if (pathname === '/api/catalog/artist') {
      const settings = loadSettings();
      const backend = url.searchParams.get('backend') || 'netease';
      const id = url.searchParams.get('id') || '';
      const name = url.searchParams.get('name') || '';
      const storefront = url.searchParams.get('storefront') || settings.storefront || 'cn';
      if (!id && !name) {
        sendJson(res, 400, { error: 'Missing artist id or name' });
        return;
      }
      const profile = await fetchUnifiedArtistProfile(
        { backend, id, name, storefront },
        settings
      );
      sendJson(res, 200, profile);
      return;
    }

    if (pathname === '/api/catalog/album') {
      const settings = loadSettings();
      const backend = url.searchParams.get('backend') || 'netease';
      const id = url.searchParams.get('id') || '';
      const title = url.searchParams.get('title') || '';
      const artist = url.searchParams.get('artist') || '';
      const storefront = url.searchParams.get('storefront') || settings.storefront || 'cn';
      if (!id && !title) {
        sendJson(res, 400, { error: 'Missing album id or title' });
        return;
      }
      const profile = await fetchUnifiedAlbumProfile(
        { backend, id, title, artist, storefront },
        settings
      );
      sendJson(res, 200, profile);
      return;
    }

    if (pathname === '/api/apple-music/open' && req.method === 'POST') {
      const settings = loadSettings();
      const body = await readJsonBody(req);
      const storefront = body.storefront || settings.storefront || 'cn';
      const autoPlay = body.autoPlay !== false;
      let targetUrl = String(body.url || body.appleMusicUrl || '').trim();
      let trackId = String(body.trackId || '').replace(/^am:/i, '').trim();

      if (!targetUrl && body.title) {
        const q = body.artist ? `${body.title} ${String(body.artist).split(/[/,&、，]/)[0].trim()}` : String(body.title);
        const found = await searchItunesCatalog(q, storefront);
        const best = (found.songs || [])
          .map((s) => ({ s, score: scoreTrackCandidate(s, body.title, body.artist || '', body.album || '', Number(body.durationSec || 0)) }))
          .sort((a, b) => b.score - a.score)[0];
        if (best?.s?.appleMusicUrl) {
          targetUrl = best.s.appleMusicUrl;
          if (!trackId) trackId = String(best.s.rawId || '');
        }
      }

      if (!trackId && targetUrl) {
        const m = targetUrl.match(/[?&]i=(\d+)/);
        if (m?.[1]) trackId = m[1];
      }

      if (!targetUrl) {
        sendJson(res, 404, { ok: false, error: '未在 Apple Music 曲库中找到匹配的歌曲链接' });
        return;
      }

      // Fetch localized storefront title/url in parallel before/during launch (e.g. US English title + Chinese title)
      const localizedPromise = trackId
        ? lookupItunesLocalizedMeta(trackId, storefront)
        : Promise.resolve(null);

      const localized = await localizedPromise;
      if (localized?.trackViewUrl) {
        targetUrl = localized.trackViewUrl;
      }

      const launched = await launchAppleMusicDesktopUri(targetUrl, storefront);
      if (!launched.ok) {
        sendJson(res, 400, launched);
        return;
      }

      let autoPlayed = false;
      let playMethod = '';
      let playReason = '';
      let playDetail = '';

      if (autoPlay && (workerProc || macWorker)) {
        const rawTitle = String(body.title || '').trim();
        const rawAlbum = String(body.album || '').trim();
        const titleCandidates = [
          rawTitle,
          toSimplifiedChinese(rawTitle),
          localized?.title || '',
        ]
          .map((s) => s.trim())
          .filter((s, i, a) => s.length > 0 && a.indexOf(s) === i);
        const albumCandidates = [
          rawAlbum,
          toSimplifiedChinese(rawAlbum),
          localized?.album || '',
        ]
          .map((s) => s.trim())
          .filter((s, i, a) => s.length > 0 && a.indexOf(s) === i);

        // Give Apple Music a brief moment to start navigating to the deep-linked album/song page
        await new Promise((r) => setTimeout(r, 650));
        const ack = await sendControlAsync({
          action: 'play_track',
          titles: titleCandidates,
          albums: albumCandidates,
          maxWaitMs: 5200,
        });
        autoPlayed = Boolean(ack?.ok);
        playMethod = ack?.method || '';
        playReason = ack?.reason || '';
        playDetail = ack?.detail || '';
      }

      sendJson(res, 200, {
        ok: true,
        uri: launched.uri,
        autoPlayed,
        method: playMethod,
        reason: playReason,
        detail: playDetail,
      });
      return;
    }

    if (pathname === '/api/catalog/search') {
      const settings = loadSettings();
      const q = url.searchParams.get('q') || '';
      const backend = url.searchParams.get('backend') || 'all';
      const storefront = url.searchParams.get('storefront') || settings.storefront || 'cn';
      if (!q.trim()) {
        sendJson(res, 200, { backend, songs: [], playlists: [], albums: [], artists: [] });
        return;
      }
      if (backend === 'all') {
        const kgSess = getKugouSessionFromSettings(settings);
        const [neRes, qqRes, kgRes, amRes] = await Promise.allSettled([
          searchNeteaseCatalog(q, settings.neteaseCookie),
          searchQqCatalog(q, settings.qqCookie),
          searchKugouCatalog(q, kgSess, 20),
          searchItunesCatalog(q, storefront),
        ]);
        const empty = { songs: [], playlists: [], albums: [], artists: [] };
        const ne = neRes.status === 'fulfilled' ? neRes.value : empty;
        const qq = qqRes.status === 'fulfilled' ? qqRes.value : empty;
        const kg = kgRes.status === 'fulfilled' ? kgRes.value : empty;
        const am = amRes.status === 'fulfilled' ? amRes.value : empty;
        sendJson(res, 200, {
          backend: 'all',
          songs: interleaveArrays([qq.songs || [], ne.songs || [], kg.songs || [], am.songs || []], 48),
          playlists: interleaveArrays([ne.playlists || [], qq.playlists || [], kg.playlists || []], 18),
          albums: interleaveArrays([qq.albums || [], ne.albums || [], kg.albums || [], am.albums || []], 20),
          artists: interleaveArrays([qq.artists || [], ne.artists || [], kg.artists || []], 14),
          byPlatform: {
            netease: { backend: 'netease', ...ne },
            qq: { backend: 'qq', ...qq },
            kugou: { backend: 'kugou', ...kg },
            itunes: { backend: 'itunes', ...am },
          },
        });
        return;
      }
      if (backend === 'qq') {
        const data = await searchQqCatalog(q, settings.qqCookie);
        sendJson(res, 200, { backend: 'qq', ...data });
        return;
      }
      if (backend === 'kugou') {
        const data = await searchKugouCatalog(q, getKugouSessionFromSettings(settings), 25);
        sendJson(res, 200, { backend: 'kugou', ...data });
        return;
      }
      if (backend === 'itunes' || backend === 'smtc') {
        const data = await searchItunesCatalog(q, storefront);
        sendJson(res, 200, { backend: 'itunes', ...data });
        return;
      }
      const data = await searchNeteaseCatalog(q, settings.neteaseCookie);
      sendJson(res, 200, { backend: 'netease', ...data });
      return;
    }

    /* ==================== Audio Stream Resolver & Range Proxy ==================== */

    if (pathname === '/api/stream/resolve') {
      const backend = url.searchParams.get('backend') || 'netease';
      const id = url.searchParams.get('id') || '';
      const mediaMid = url.searchParams.get('mediaMid') || '';
      const hqHash = url.searchParams.get('hqHash') || '';
      const sqHash = url.searchParams.get('sqHash') || '';
      const albumId = url.searchParams.get('albumId') || '';
      const albumAudioId = url.searchParams.get('albumAudioId') || '';
      const extraOpts = { hqHash, sqHash, albumId, albumAudioId };
      const title = url.searchParams.get('title') || '';
      const artist = url.searchParams.get('artist') || '';
      const album = url.searchParams.get('album') || '';
      const durationSec = Number(url.searchParams.get('duration') || '0') || 0;
      const allowFallback = url.searchParams.get('fallback') !== '0';
      const excludeBackends = String(url.searchParams.get('excludeBackends') || '')
        .split(',')
        .map((s) => s.trim().toLowerCase())
        .filter(Boolean);
      const excludeSet = new Set(excludeBackends);

      if (!id && !title) {
        sendJson(res, 400, { ok: false, error: 'Missing track id or title' });
        return;
      }

      // Apple Music catalog tracks OR explicit primary-backend exclusion failover -> cross-platform smart audio match
      if (backend === 'itunes' || backend === 'smtc' || excludeSet.has(backend.toLowerCase())) {
        const fb = await resolveCrossPlatformFallback({
          title,
          artist,
          album,
          durationSec,
          excludeBackends,
        });
        if (fb) {
          const proxyParams = new URLSearchParams({
            backend: fb.backend,
            id: fb.id,
            ...(fb.mediaMid ? { mediaMid: fb.mediaMid } : {}),
            ...(fb.hqHash ? { hqHash: fb.hqHash } : {}),
            ...(fb.sqHash ? { sqHash: fb.sqHash } : {}),
            ...(fb.albumId ? { albumId: fb.albumId } : {}),
            ...(fb.albumAudioId ? { albumAudioId: fb.albumAudioId } : {}),
          });
          const srcName =
            fb.backend === 'qq' ? 'QQ 音乐' : fb.backend === 'kugou' ? '酷狗概念版' : '网易云音乐';
          const extSuffix = fb.stream.ext ? `.${String(fb.stream.ext).toLowerCase()}` : '';
          sendJson(res, 200, {
            ok: true,
            audioUrl: `/api/stream/audio${extSuffix}?${proxyParams.toString()}`,
            qualityLabel: `${srcName}${excludeSet.size > 0 ? '容灾' : '跨源'} · ${fb.stream.qualityLabel}`,
            bitrateKbps: fb.stream.bitrateKbps,
            ext: fb.stream.ext,
            isTrial: Boolean(fb.stream.isTrial),
            fallbackUsed: true,
            resolvedBackend: fb.backend,
            resolvedId: fb.id,
            matchedAlbum: fb.matchedAlbum || '',
            matchedDurationSec: fb.matchedDurationSec || 0,
            matchedQqSongId: fb.matchedQqSongId || '',
            fallbackReason:
              excludeSet.size > 0
                ? `原播放节点异常，已自动切换 ${srcName} 音源继续播放`
                : `已跨源匹配 ${srcName} 同名音源（${fb.matchedTitle} - ${fb.matchedArtist}）`,
          });
          return;
        }
        sendJson(res, 404, {
          ok: false,
          error:
            excludeSet.size > 0
              ? '其他平台也未找到可用备用音源'
              : '未在网易云/QQ/酷狗找到可播同名音源，请点击在 Apple Music 中播放',
        });
        return;
      }

      let primaryStream = null;
      let primaryErr = null;
      try {
        primaryStream = await resolveCachedStream(backend, id, mediaMid, false, {
          ...extraOpts,
          durationSec,
        });
      } catch (err) {
        primaryErr = err;
      }

      // If primary platform failed (copyright/VIP) OR only returned a 30s VIP trial, auto-check the other platform!
      if (allowFallback && title && (!primaryStream || primaryStream.isTrial)) {
        const fb = await resolveCrossPlatformFallback({
          title,
          artist,
          album,
          durationSec,
          excludeBackend: backend,
          excludeBackends,
        });
        if (fb && (!primaryStream || !fb.stream.isTrial)) {
          const proxyParams = new URLSearchParams({
            backend: fb.backend,
            id: fb.id,
            ...(fb.mediaMid ? { mediaMid: fb.mediaMid } : {}),
            ...(fb.hqHash ? { hqHash: fb.hqHash } : {}),
            ...(fb.sqHash ? { sqHash: fb.sqHash } : {}),
            ...(fb.albumId ? { albumId: fb.albumId } : {}),
            ...(fb.albumAudioId ? { albumAudioId: fb.albumAudioId } : {}),
          });
          const fromName =
            backend === 'qq' ? 'QQ 音乐' : backend === 'kugou' ? '酷狗' : '网易云';
          const toName =
            fb.backend === 'qq' ? 'QQ 音乐' : fb.backend === 'kugou' ? '酷狗概念版' : '网易云音乐';
          const extSuffix = fb.stream.ext ? `.${String(fb.stream.ext).toLowerCase()}` : '';
          sendJson(res, 200, {
            ok: true,
            audioUrl: `/api/stream/audio${extSuffix}?${proxyParams.toString()}`,
            qualityLabel: `${toName}替补 · ${fb.stream.qualityLabel}`,
            bitrateKbps: fb.stream.bitrateKbps,
            ext: fb.stream.ext,
            isTrial: Boolean(fb.stream.isTrial),
            fallbackUsed: true,
            resolvedBackend: fb.backend,
            resolvedId: fb.id,
            matchedAlbum: fb.matchedAlbum || '',
            matchedDurationSec: fb.matchedDurationSec || 0,
            matchedQqSongId: fb.matchedQqSongId || '',
            fallbackReason: primaryStream?.isTrial
              ? `${fromName}仅限试听，已自动切换 ${toName} 完整音源`
              : `${fromName}版权/VIP 受限，已自动切换 ${toName} 同名音源`,
          });
          return;
        }
      }

      if (!primaryStream) {
        throw primaryErr || new Error('无法解析音频流');
      }

      const proxyParams = new URLSearchParams({
        backend,
        id,
        ...(mediaMid ? { mediaMid } : {}),
        ...(hqHash ? { hqHash } : {}),
        ...(sqHash ? { sqHash } : {}),
        ...(albumId ? { albumId } : {}),
        ...(albumAudioId ? { albumAudioId } : {}),
      });
      const extSuffix = primaryStream.ext ? `.${String(primaryStream.ext).toLowerCase()}` : '';
      sendJson(res, 200, {
        ok: true,
        audioUrl: `/api/stream/audio${extSuffix}?${proxyParams.toString()}`,
        qualityLabel: primaryStream.qualityLabel,
        bitrateKbps: primaryStream.bitrateKbps,
        ext: primaryStream.ext,
        isTrial: Boolean(primaryStream.isTrial),
        fallbackUsed: false,
        resolvedBackend: backend,
        resolvedId: id,
      });
      return;
    }

    if (pathname === '/api/stream/audio' || pathname.startsWith('/api/stream/audio.')) {
      const backend = url.searchParams.get('backend') || 'netease';
      const id = url.searchParams.get('id') || '';
      const mediaMid = url.searchParams.get('mediaMid') || '';
      const extraOpts = {
        hqHash: url.searchParams.get('hqHash') || '',
        sqHash: url.searchParams.get('sqHash') || '',
        albumId: url.searchParams.get('albumId') || '',
        albumAudioId: url.searchParams.get('albumAudioId') || '',
      };
      if (!id) {
        sendJson(res, 400, { error: 'Missing track id' });
        return;
      }

      const fetchUpstreamUrl = async (streamInfo, targetUrl) => {
        const headers = {
          'User-Agent': DEFAULT_UA,
          Referer: streamInfo.referer,
          ...(streamInfo.cookie ? { Cookie: streamInfo.cookie } : {}),
          ...(req.headers.range ? { Range: req.headers.range } : {}),
        };
        // CRITICAL: Only time out initial connect/headers! Never attach AbortSignal.timeout()
        // to the body stream, or long FLAC Range downloads get killed at 20s and stall <audio>!
        const controller = new AbortController();
        const connectTimer = setTimeout(() => controller.abort(), 15000);
        const onClientClose = () => controller.abort();
        req.once('close', onClientClose);
        try {
          const resp = await fetch(targetUrl, { headers, signal: controller.signal });
          clearTimeout(connectTimer);
          return { resp, controller, onClientClose };
        } catch (err) {
          clearTimeout(connectTimer);
          req.off('close', onClientClose);
          throw err;
        }
      };

      const fetchUpstreamWithMirrors = async (streamInfo) => {
        const urls = [streamInfo.url, ...(Array.isArray(streamInfo.backupUrls) ? streamInfo.backupUrls : [])].filter(
          (u, idx, arr) => Boolean(u) && arr.indexOf(u) === idx
        );
        let lastFetched = null;
        let lastErr = null;
        for (let i = 0; i < urls.length; i += 1) {
          try {
            const attempt = await fetchUpstreamUrl(streamInfo, urls[i]);
            if (attempt.resp.ok || attempt.resp.status === 206 || i === urls.length - 1) {
              return attempt;
            }
            try {
              await attempt.resp.body?.cancel();
            } catch {}
            req.off('close', attempt.onClientClose);
            lastFetched = attempt;
          } catch (err) {
            lastErr = err;
          }
        }
        if (lastFetched) return lastFetched;
        throw lastErr || new Error('Upstream audio fetch failed');
      };

      const forceInitialRefresh = Number(url.searchParams.get('_retry') || '0') > 0;
      const shouldRefreshStatus = (status) =>
        status === 401 || status === 403 || status === 404 || status === 410 || status >= 500;

      let stream = await resolveCachedStream(backend, id, mediaMid, forceInitialRefresh, extraOpts);
      let fetched = null;
      let fetchErr = null;
      try {
        fetched = await fetchUpstreamWithMirrors(stream);
      } catch (err) {
        fetchErr = err;
      }

      // If cached signed CDN URL expired/failed (401/403/404/410/5xx or network error), refresh stream URL once cleanly
      if (!forceInitialRefresh && (!fetched || shouldRefreshStatus(fetched.resp.status))) {
        if (fetched) {
          try {
            await fetched.resp.body?.cancel();
          } catch {}
          req.off('close', fetched.onClientClose);
        }
        stream = await resolveCachedStream(backend, id, mediaMid, true, extraOpts);
        fetched = await fetchUpstreamWithMirrors(stream);
        fetchErr = null;
      }
      if (!fetched) {
        throw fetchErr || new Error('Upstream audio fetch failed');
      }

      const { resp: upstream, controller, onClientClose } = fetched;
      if (!upstream.ok && upstream.status !== 206) {
        req.off('close', onClientClose);
        sendJson(res, upstream.status, { error: `Upstream audio HTTP ${upstream.status}` });
        return;
      }
      const extMimeMap = {
        flac: 'audio/flac',
        m4a: 'audio/mp4',
        mp4: 'audio/mp4',
        aac: 'audio/aac',
        mp3: 'audio/mpeg',
        ogg: 'audio/ogg',
        wav: 'audio/wav',
      };
      const extKey = String(stream.ext || '').toLowerCase();
      const respHeaders = {
        // 网易云等 CDN 常对 FLAC 文件错误返回 audio/mpeg，必须优先按真实格式声明 MIME，
        // 否则 AVPlayer 会把无损 FLAC 当作 MP3 做线性字节估算导致跳转严重错位
        'Content-Type': extMimeMap[extKey] || upstream.headers.get('content-type') || 'audio/mpeg',
        'Cache-Control': 'no-store',
      };
      const upstreamAcceptRanges = upstream.headers.get('accept-ranges');
      if (upstreamAcceptRanges) {
        respHeaders['Accept-Ranges'] = upstreamAcceptRanges;
      } else if (upstream.status === 206) {
        respHeaders['Accept-Ranges'] = 'bytes';
      }
      const contentLen = upstream.headers.get('content-length');
      if (contentLen) respHeaders['Content-Length'] = contentLen;
      const contentRange = upstream.headers.get('content-range');
      if (contentRange) respHeaders['Content-Range'] = contentRange;

      res.writeHead(upstream.status, respHeaders);
      if (upstream.body) {
        const nodeStream = Readable.fromWeb(upstream.body);
        let finished = false;
        const cleanup = () => {
          if (finished) return;
          finished = true;
          req.off('close', onClientClose);
        };
        nodeStream.on('error', () => {
          cleanup();
          // Destroy (not end) so browser knows transfer aborted and can auto-retry with Range
          try {
            if (!res.writableEnded) res.destroy();
          } catch {}
        });
        nodeStream.on('end', cleanup);
        res.on('close', () => {
          cleanup();
          controller.abort();
          nodeStream.destroy();
        });
        nodeStream.pipe(res);
      } else {
        req.off('close', onClientClose);
        res.end();
      }
      return;
    }

    /* ==================== CORS-Safe Artwork Proxy (for WebGL2 Color Extraction) ==================== */

    if (pathname === '/api/artwork') {
      const targetUrl = url.searchParams.get('url') || '';
      if (!isAllowedArtworkUrl(targetUrl)) {
        sendJson(res, 400, { error: 'Invalid or disallowed artwork host' });
        return;
      }
      const upstream = await fetch(targetUrl, {
        headers: {
          'User-Agent': DEFAULT_UA,
          Referer: targetUrl.includes('qq.com') || targetUrl.includes('gtimg.cn')
            ? 'https://y.qq.com/'
            : 'https://music.163.com/',
        },
        redirect: 'manual',
        signal: AbortSignal.timeout(8000),
      });
      if (upstream.status >= 300 && upstream.status < 400) {
        sendJson(res, 403, { error: 'Redirects are blocked for artwork proxy' });
        return;
      }
      if (!upstream.ok) {
        res.writeHead(upstream.status);
        res.end();
        return;
      }
      const ctype = (upstream.headers.get('content-type') || '').toLowerCase();
      if (!ctype.startsWith('image/')) {
        sendJson(res, 415, { error: 'Upstream artwork is not an image' });
        return;
      }
      const contentLenHeader = Number(upstream.headers.get('content-length') || 0);
      const maxArtworkBytes = 10 * 1024 * 1024;
      if (contentLenHeader > maxArtworkBytes) {
        sendJson(res, 413, { error: 'Artwork exceeds 10MB limit' });
        return;
      }
      const buf = Buffer.from(await upstream.arrayBuffer());
      if (buf.length > maxArtworkBytes) {
        sendJson(res, 413, { error: 'Artwork exceeds 10MB limit' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': ctype || 'image/jpeg',
        'Cache-Control': 'public, max-age=3600',
        'Content-Length': String(buf.length),
      });
      res.end(buf);
      return;
    }

    if (tryServeStaticAsset(req, res, pathname)) {
      return;
    }

    sendJson(res, 404, { error: 'Not found' });
  } catch (err) {
    const rawStatus = Number(err?.statusCode);
    const status =
      Number.isInteger(rawStatus) && rawStatus >= 400 && rawStatus <= 599 ? rawStatus : 500;
    console.error(`[bridge] ${req.method} ${pathname} error:`, err?.message || err);
    if (!res.headersSent) {
      if (status === 413) {
        res.setHeader('Connection', 'close');
      }
      sendJson(res, status, { ok: false, error: err?.message || 'Internal server error' });
    } else {
      try {
        res.end();
      } catch {}
    }
  }
});

function stopWorkers() {
  isShuttingDown = true;
  if (workerRestartTimer) {
    clearTimeout(workerRestartTimer);
    workerRestartTimer = null;
  }
  for (const res of sseClients) {
    try {
      res.end();
    } catch {}
  }
  sseClients.clear();
  if (workerProc) {
    const pid = workerProc.pid;
    try {
      workerProc.kill();
    } catch {}
    if (process.platform === 'win32' && pid) {
      try {
        execFile('taskkill', ['/pid', String(pid), '/T', '/F'], { windowsHide: true }, () => {});
      } catch {}
    }
    workerProc = null;
  }
  if (macWorker) {
    try {
      macWorker.stop();
    } catch {}
    macWorker = null;
  }
}

export async function startBridgeServer(options = {}) {
  isShuttingDown = false;
  if (options.dataDir) {
    runtimeDataDir = path.resolve(options.dataDir);
    fs.mkdirSync(runtimeDataDir, { recursive: true });
    runtimeCmdFile = path.join(runtimeDataDir, '.smtc-cmd.txt');
    setSettingsDataDir(runtimeDataDir);
    setLibraryDataDir(runtimeDataDir);
    setLyricsCacheDir(runtimeDataDir);
    setPlatformMirrorsDir(runtimeDataDir);
  }
  if (options.workerScriptPath) {
    runtimeWorkerScript = path.resolve(options.workerScriptPath);
  }
  if (options.staticDir) {
    runtimeStaticDir = path.resolve(options.staticDir);
  }
  runtimeHost = options.host || runtimeHost;
  const preferredPort =
    options.port !== undefined && options.port !== null && options.port !== ''
      ? Number(options.port)
      : Number(runtimePort || 5174);
  const allowPortFallback = Boolean(options.allowPortFallback);

  const tryListen = (portToUse) =>
    new Promise((resolve, reject) => {
      const onError = (err) => {
        server.off('listening', onListening);
        reject(err);
      };
      const onListening = () => {
        server.off('error', onError);
        const addr = server.address();
        const boundPort = typeof addr === 'object' && addr ? addr.port : portToUse;
        resolve(boundPort);
      };
      server.once('error', onError);
      server.once('listening', onListening);
      server.listen(portToUse, runtimeHost);
    });

  let boundPort;
  try {
    boundPort = await tryListen(preferredPort);
  } catch (err) {
    if (allowPortFallback && err?.code === 'EADDRINUSE') {
      boundPort = await tryListen(0);
    } else {
      throw err;
    }
  }

  runtimePort = boundPort;
  const lanUrls = getLanUrls(boundPort);
  console.log(`[bridge] Glow Music Bridge listening on ${runtimeHost}:${boundPort}`);
  console.log(`[bridge] Local: http://127.0.0.1:${boundPort}`);
  if (lanUrls.length > 0) {
    console.log(`[bridge] LAN (iPhone Wi-Fi): ${lanUrls.join(' , ')}`);
  }
  if (!options.disableSmtcWorker) {
    startSmtcWorker();
    setTimeout(() => {
      try {
        void Promise.resolve(prewarmLyricsIndexes()).catch(() => {});
      } catch {}
    }, 1500);
  }

  return {
    port: boundPort,
    host: runtimeHost,
    url: `http://127.0.0.1:${boundPort}`,
    close: () =>
      new Promise((resolve) => {
        stopWorkers();
        try {
          server.closeIdleConnections?.();
          server.closeAllConnections?.();
        } catch {}
        const fallback = setTimeout(resolve, 400);
        server.close(() => {
          clearTimeout(fallback);
          resolve();
        });
      }),
  };
}

const isMainEntry =
  typeof process.argv[1] === 'string' &&
  path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMainEntry) {
  void startBridgeServer({
    port: runtimePort,
    host: runtimeHost,
    dataDir: process.env.GLOW_DATA_DIR || '',
    staticDir: process.env.GLOW_STATIC_DIR || '',
    allowPortFallback: false,
  });

  process.on('SIGINT', () => {
    stopWorkers();
    process.exit(0);
  });
  process.on('SIGTERM', () => {
    stopWorkers();
    process.exit(0);
  });
}
