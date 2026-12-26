import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const SYNC_PLATFORMS = ['netease', 'qq', 'kugou'];

let activeMirrorsDir = process.env.GLOW_DATA_DIR
  ? path.join(path.resolve(process.env.GLOW_DATA_DIR), 'mirrors')
  : path.join(__dirname, '.platform-mirrors');

export function setPlatformMirrorsDir(dir) {
  if (!dir) return;
  activeMirrorsDir = path.join(path.resolve(dir), 'mirrors');
  try {
    fs.mkdirSync(activeMirrorsDir, { recursive: true });
  } catch {}
}

export function normalizeStrictOrigin(track) {
  if (!track || typeof track !== 'object') return null;
  const backend = String(track.backend || '').trim().toLowerCase();
  const raw = String(track.rawId || track.id || '').trim();
  if (backend === 'netease' || raw.toLowerCase().startsWith('ne:') || raw.toLowerCase().startsWith('netease:')) {
    const songId = raw.replace(/^(?:ne-song:|ne:|netease:)/i, '').trim();
    if (/^\d+$/.test(songId)) {
      return { platform: 'netease', songId, strictKey: `netease:song_id:${songId}` };
    }
  }
  if (backend === 'qq' || raw.toLowerCase().startsWith('qq:')) {
    const songMid = raw.replace(/^(?:qq-song:|qq:)/i, '').trim();
    if (songMid) {
      return { platform: 'qq', songId: songMid, strictKey: `qq:song_mid:${songMid}` };
    }
  }
  if (backend === 'kugou' || raw.toLowerCase().startsWith('kugou:') || raw.toLowerCase().startsWith('kg:')) {
    const hash = raw.replace(/^(?:kugou:|kg:)/i, '').trim().toLowerCase();
    if (hash) {
      return { platform: 'kugou', songId: hash, strictKey: `kugou:hash:${hash}` };
    }
  }
  return null;
}

function mirrorFilePath(platform, accountKey) {
  const safe = String(accountKey || '').replace(/[^A-Za-z0-9_-]/g, '_');
  return path.join(activeMirrorsDir, `mirror-${platform}-${safe}.json`);
}

function emptySnapshot(platform, accountKey = '', generation = 0) {
  return {
    provider: platform,
    accountKey,
    generation,
    snapshotVersion: 0,
    likedContainerId: null,
    likedDirId: null,
    likedListVer: null,
    likedTracks: [],
    createdPlaylists: [],
    collectedPlaylists: [],
    likedSongKeys: [],
    kugouFileIdByHash: {},
    coverage: 'unknown',
    lastSyncedAt: 0,
  };
}

/**
 * 1:1 移植 iOS AccountLibrarySync.swift：
 * - 按 (platform, accountKey, generation) 严格隔离三端喜欢与歌单镜像，换号/退出立即清理旧磁盘快照
 * - 并发刷新单飞合并 + 递增 seq 防慢响应回退覆盖 + 刷新在途已确认红心增量重放
 * - 分页中断时绝不用 partial 快照覆盖已有完整快照
 */
export function createPlatformSyncCoordinator(adapters = {}) {
  const scopes = new Map();
  const generations = new Map(SYNC_PLATFORMS.map((p) => [p, 0]));
  const snapshots = new Map();
  const lastErrors = new Map();
  const refreshSeq = new Map(SYNC_PLATFORMS.map((p) => [p, 0]));
  const lastCommittedSeq = new Map(SYNC_PLATFORMS.map((p) => [p, 0]));
  const mutationSeq = new Map(SYNC_PLATFORMS.map((p) => [p, 0]));
  const inFlightRefresh = new Map();
  const confirmedDeltas = new Map();
  const favoriteQueues = new Map();

  function persistSnapshotAtomic(platform, snap) {
    if (!snap?.accountKey) return;
    try {
      fs.mkdirSync(activeMirrorsDir, { recursive: true });
      const target = mirrorFilePath(platform, snap.accountKey);
      const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(snap), 'utf8');
      fs.renameSync(tmp, target);
    } catch (err) {
      console.warn(`[platformSync] Failed to persist ${platform} mirror:`, err.message);
    }
  }

  function deleteMirrorFile(platform, accountKey) {
    if (!accountKey) return;
    try {
      const target = mirrorFilePath(platform, accountKey);
      if (fs.existsSync(target)) fs.unlinkSync(target);
    } catch {}
  }

  function loadSnapshotFromDisk(platform, accountKey) {
    if (!accountKey) return null;
    try {
      const target = mirrorFilePath(platform, accountKey);
      if (!fs.existsSync(target)) return null;
      const parsed = JSON.parse(fs.readFileSync(target, 'utf8'));
      if (parsed?.provider === platform && parsed?.accountKey === accountKey) {
        return {
          ...emptySnapshot(platform, accountKey),
          ...parsed,
          likedTracks: Array.isArray(parsed.likedTracks) ? parsed.likedTracks : [],
          createdPlaylists: Array.isArray(parsed.createdPlaylists) ? parsed.createdPlaylists : [],
          collectedPlaylists: Array.isArray(parsed.collectedPlaylists) ? parsed.collectedPlaylists : [],
          likedSongKeys: Array.isArray(parsed.likedSongKeys) ? parsed.likedSongKeys : [],
          kugouFileIdByHash:
            parsed.kugouFileIdByHash && typeof parsed.kugouFileIdByHash === 'object'
              ? parsed.kugouFileIdByHash
              : {},
        };
      }
    } catch {}
    return null;
  }

  function applyFavoriteDelta(snap, liked, track, origin) {
    const keySet = new Set(snap.likedSongKeys || []);
    if (liked) {
      keySet.add(origin.strictKey);
      const exists = snap.likedTracks.some((t) => normalizeStrictOrigin(t)?.strictKey === origin.strictKey);
      if (!exists && track) {
        snap.likedTracks = [track, ...snap.likedTracks];
      }
    } else {
      keySet.delete(origin.strictKey);
      if (origin.platform === 'kugou') {
        delete snap.kugouFileIdByHash[origin.songId.toLowerCase()];
      }
      snap.likedTracks = snap.likedTracks.filter((t) => normalizeStrictOrigin(t)?.strictKey !== origin.strictKey);
    }
    snap.likedSongKeys = Array.from(keySet);
  }

  function updateAccount(platform, rawAccountKey) {
    if (!SYNC_PLATFORMS.includes(platform)) return null;
    const accountKey = String(rawAccountKey || '').trim();
    const existing = scopes.get(platform);

    if (!accountKey) {
      if (existing || snapshots.has(platform)) {
        const nextGen = (generations.get(platform) || 0) + 1;
        generations.set(platform, nextGen);
        if (existing?.accountKey) deleteMirrorFile(platform, existing.accountKey);
        scopes.delete(platform);
        snapshots.delete(platform);
        lastErrors.delete(platform);
        inFlightRefresh.delete(platform);
        confirmedDeltas.delete(platform);
        lastCommittedSeq.set(platform, 0);
      }
      return null;
    }

    if (existing && existing.accountKey === accountKey) {
      return existing;
    }

    const nextGen = (generations.get(platform) || 0) + 1;
    generations.set(platform, nextGen);
    if (existing?.accountKey && existing.accountKey !== accountKey) {
      deleteMirrorFile(platform, existing.accountKey);
    }
    const scope = { provider: platform, accountKey, generation: nextGen };
    scopes.set(platform, scope);
    lastErrors.delete(platform);
    inFlightRefresh.delete(platform);
    confirmedDeltas.delete(platform);
    lastCommittedSeq.set(platform, 0);

    const restored = loadSnapshotFromDisk(platform, accountKey);
    if (restored) {
      restored.generation = nextGen;
      snapshots.set(platform, restored);
    } else {
      snapshots.delete(platform);
    }
    return scope;
  }

  function applyConfirmedFavorite(platform, liked, track, origin, scope, extraFileId = '') {
    const active = scopes.get(platform);
    if (!active || active.accountKey !== scope.accountKey || active.generation !== scope.generation) return;
    const snap = snapshots.get(platform)
      ? {
          ...snapshots.get(platform),
          likedTracks: [...snapshots.get(platform).likedTracks],
          likedSongKeys: [...snapshots.get(platform).likedSongKeys],
          kugouFileIdByHash: { ...snapshots.get(platform).kugouFileIdByHash },
        }
      : emptySnapshot(platform, scope.accountKey, scope.generation);

    applyFavoriteDelta(snap, liked, track, origin);
    if (liked && platform === 'kugou' && extraFileId && Number(extraFileId) > 0) {
      snap.kugouFileIdByHash[origin.songId.toLowerCase()] = String(extraFileId);
    }
    snap.snapshotVersion = (snap.snapshotVersion || 0) + 1;
    snapshots.set(platform, snap);

    const mSeq = (mutationSeq.get(platform) || 0) + 1;
    mutationSeq.set(platform, mSeq);
    if (inFlightRefresh.has(platform)) {
      const map = confirmedDeltas.get(platform) || new Map();
      map.set(origin.strictKey, {
        liked,
        track,
        origin,
        scope,
        mutationSeq: mSeq,
        extraFileId: extraFileId || '',
      });
      confirmedDeltas.set(platform, map);
    }

    persistSnapshotAtomic(platform, snap);
  }

  async function refreshPlatform(platform, { force = false } = {}) {
    const scope = scopes.get(platform);
    const adapter = adapters[platform];
    if (!scope || !adapter?.fetchSnapshot) {
      return { ok: false, platform, skipped: true };
    }

    const existing = snapshots.get(platform);
    if (!force) {
      const running = inFlightRefresh.get(platform);
      if (running && running.scope.accountKey === scope.accountKey && running.scope.generation === scope.generation) {
        return running.promise;
      }
      if (
        existing &&
        (existing.coverage === 'complete' || existing.coverage === 'capped') &&
        Date.now() - Number(existing.lastSyncedAt || 0) < 90_000
      ) {
        return { ok: true, platform, cached: true, snapshot: existing };
      }
    }

    const seq = (refreshSeq.get(platform) || 0) + 1;
    refreshSeq.set(platform, seq);
    const startMutationSeq = mutationSeq.get(platform) || 0;

    const promise = (async () => {
      try {
        const freshRaw = await adapter.fetchSnapshot(scope);
        const curScope = scopes.get(platform);
        if (
          !curScope ||
          curScope.accountKey !== scope.accountKey ||
          curScope.generation !== scope.generation ||
          seq < (lastCommittedSeq.get(platform) || 0)
        ) {
          return { ok: false, platform, stale: true };
        }

        const fresh = {
          ...emptySnapshot(platform, scope.accountKey, scope.generation),
          ...freshRaw,
          provider: platform,
          accountKey: scope.accountKey,
          generation: scope.generation,
          likedTracks: Array.isArray(freshRaw?.likedTracks) ? [...freshRaw.likedTracks] : [],
          createdPlaylists: Array.isArray(freshRaw?.createdPlaylists) ? [...freshRaw.createdPlaylists] : [],
          collectedPlaylists: Array.isArray(freshRaw?.collectedPlaylists) ? [...freshRaw.collectedPlaylists] : [],
          likedSongKeys: Array.isArray(freshRaw?.likedSongKeys) ? [...freshRaw.likedSongKeys] : [],
          kugouFileIdByHash:
            freshRaw?.kugouFileIdByHash && typeof freshRaw.kugouFileIdByHash === 'object'
              ? { ...freshRaw.kugouFileIdByHash }
              : {},
        };

        // Replay confirmed local mutations that occurred while this refresh was in flight
        const deltas = confirmedDeltas.get(platform);
        if (deltas?.size) {
          const ordered = Array.from(deltas.values())
            .filter(
              (d) =>
                d.scope.accountKey === scope.accountKey &&
                d.scope.generation === scope.generation &&
                d.mutationSeq > startMutationSeq
            )
            .sort((a, b) => a.mutationSeq - b.mutationSeq);
          for (const d of ordered) {
            applyFavoriteDelta(fresh, d.liked, d.track, d.origin);
            if (d.liked && platform === 'kugou' && d.extraFileId) {
              fresh.kugouFileIdByHash[d.origin.songId.toLowerCase()] = d.extraFileId;
            }
          }
        }

        const prevSnap = snapshots.get(platform);
        if (
          fresh.coverage !== 'complete' &&
          fresh.coverage !== 'capped' &&
          prevSnap &&
          prevSnap.accountKey === scope.accountKey &&
          (prevSnap.coverage === 'complete' || prevSnap.coverage === 'capped')
        ) {
          lastErrors.set(platform, '列表分页未完整拉取，已保留上次完整快照');
          return { ok: false, platform, preservedPrevious: true, error: lastErrors.get(platform), snapshot: prevSnap };
        }

        fresh.snapshotVersion = Math.max(fresh.snapshotVersion || 0, (prevSnap?.snapshotVersion || 0) + 1);
        fresh.lastSyncedAt = Date.now();
        lastCommittedSeq.set(platform, seq);
        snapshots.set(platform, fresh);
        lastErrors.delete(platform);
        persistSnapshotAtomic(platform, fresh);
        return { ok: true, platform, snapshot: fresh };
      } catch (err) {
        const curScope = scopes.get(platform);
        if (
          curScope &&
          curScope.accountKey === scope.accountKey &&
          curScope.generation === scope.generation &&
          seq >= (lastCommittedSeq.get(platform) || 0)
        ) {
          lastErrors.set(platform, err?.message || '同步失败');
        }
        return { ok: false, platform, error: err?.message || '同步失败', snapshot: snapshots.get(platform) || null };
      } finally {
        if (inFlightRefresh.get(platform)?.seq === seq) {
          inFlightRefresh.delete(platform);
          confirmedDeltas.delete(platform);
        }
      }
    })();

    inFlightRefresh.set(platform, { scope, seq, promise });
    return promise;
  }

  async function refreshAllLoggedIn({ force = false } = {}) {
    const loggedIn = SYNC_PLATFORMS.filter((p) => scopes.has(p));
    const settled = await Promise.all(loggedIn.map((p) => refreshPlatform(p, { force })));
    return settled;
  }

  async function syncFavorite(track, desired) {
    const origin = normalizeStrictOrigin(track);
    if (!origin) {
      return { ok: true, synced: false, remote: 'local_only', message: desired ? '已在本机标记喜欢' : '已在本机取消喜欢' };
    }
    const platform = origin.platform;
    const scope = scopes.get(platform);
    const adapter = adapters[platform];
    const displayName =
      platform === 'netease' ? '网易云音乐' : platform === 'qq' ? 'QQ 音乐' : '酷狗概念版';

    if (!scope || !adapter?.setFavorite) {
      return {
        ok: true,
        synced: false,
        platform,
        remote: 'not_logged_in',
        message: desired ? `已在本机标记喜欢（${displayName}未登录）` : `已在本机取消喜欢（${displayName}未登录）`,
      };
    }

    const opKey = `${scope.provider}:${scope.accountKey}|${origin.strictKey}`;
    const prevQueue = favoriteQueues.get(opKey) || Promise.resolve();

    const run = prevQueue.catch(() => {}).then(async () => {
      const curScope = scopes.get(platform);
      if (!curScope || curScope.accountKey !== scope.accountKey || curScope.generation !== scope.generation) {
        return { ok: false, synced: false, platform, message: `${displayName}账号已切换，已取消旧同步` };
      }
      const snap = snapshots.get(platform) || null;
      const result = await adapter.setFavorite({
        track,
        desired: Boolean(desired),
        origin,
        scope,
        snapshot: snap,
      });
      if (result?.ok) {
        applyConfirmedFavorite(platform, Boolean(desired), track, origin, scope, result.fileId || '');
        return {
          ok: true,
          synced: true,
          platform,
          message: desired ? `已同步喜欢到${displayName}` : `已从${displayName}取消喜欢`,
        };
      }
      return {
        ok: false,
        synced: false,
        platform,
        message: result?.message || `${displayName}同步失败`,
      };
    });

    favoriteQueues.set(opKey, run);
    try {
      return await run;
    } finally {
      if (favoriteQueues.get(opKey) === run) {
        favoriteQueues.delete(opKey);
      }
    }
  }

  function getStateSummary() {
    const out = {};
    for (const p of SYNC_PLATFORMS) {
      const scope = scopes.get(p) || null;
      const snap = snapshots.get(p) || null;
      out[p] = {
        platform: p,
        loggedIn: Boolean(scope),
        accountKey: scope?.accountKey || '',
        loading: inFlightRefresh.has(p),
        error: lastErrors.get(p) || '',
        snapshot: snap,
      };
    }
    return out;
  }

  return {
    updateAccount,
    refreshPlatform,
    refreshAllLoggedIn,
    syncFavorite,
    getStateSummary,
    getSnapshot: (platform) => snapshots.get(platform) || null,
    getScope: (platform) => scopes.get(platform) || null,
  };
}
