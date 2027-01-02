import {
  classifyArtistReleases,
  cleanEditorialText,
  fallbackAppleStorefronts,
  formatChineseDate,
  normalizeMatchToken,
  selectBestItunesArtistCandidate,
} from './catalogProfileHelpers.mjs';
import { fetchKugouAlbumProfile, fetchKugouArtistProfile } from './kugouService.mjs';
import { fetchNeteaseAlbumProfile, fetchNeteaseArtistProfile } from './neteaseService.mjs';
import { toSimplifiedChinese } from './providers/tcrrryMatch.mjs';
import { fetchQqAlbumProfile, fetchQqArtistProfile } from './qqService.mjs';

const DEFAULT_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

function upgradeItunesArtwork(raw) {
  const s = String(raw || '').trim();
  if (!s) return '';
  return s
    .replace(/100x100bb/gi, '800x800bb')
    .replace(/60x60bb/gi, '800x800bb')
    .replace(/^http:\/\//i, 'https://');
}

async function fetchItunesJson(url, timeoutMs = 8000) {
  const resp = await fetch(url, {
    headers: { 'User-Agent': DEFAULT_UA },
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!resp.ok) throw new Error(`Apple 目录接口 HTTP ${resp.status}`);
  const json = await resp.json();
  return Array.isArray(json?.results) ? json.results : [];
}

function parseItunesSong(row, storefront) {
  const tid = row?.trackId ? String(row.trackId) : '';
  const title = String(row?.trackName || '').trim();
  if (!tid || !title) return null;
  const durMs = Number(row?.trackTimeMillis || 0);
  return {
    id: `itunes:${tid}`,
    rawId: tid,
    backend: 'itunes',
    title,
    artist: String(row?.artistName || '未知艺人').trim(),
    artistId: row?.artistId ? String(row.artistId) : undefined,
    album: String(row?.collectionName || '').trim(),
    albumId: row?.collectionId ? String(row.collectionId) : undefined,
    discNumber: Number(row?.discNumber || 0) || undefined,
    trackNumber: Number(row?.trackNumber || 0) || undefined,
    durationSec: durMs > 0 ? Math.round(durMs / 1000) : 0,
    artworkUrl: upgradeItunesArtwork(row?.artworkUrl100 || row?.artworkUrl60 || ''),
    previewUrl: row?.previewUrl || undefined,
    appleMusicUrl: row?.trackViewUrl || `https://music.apple.com/${storefront}/song/${tid}`,
    traits: ['lossless'],
  };
}

function parseItunesAlbumCard(row) {
  const cid = row?.collectionId ? String(row.collectionId) : '';
  const title = String(row?.collectionName || '').trim();
  if (!cid || !title) return null;
  const releaseRaw = String(row?.releaseDate || '');
  return {
    id: cid,
    kind: 'itunes-album',
    backend: 'itunes',
    title,
    subtitle: String(row?.artistName || 'Apple Music 专辑').trim(),
    description: row?.primaryGenreName || undefined,
    badge: '专辑',
    artworkUrl: upgradeItunesArtwork(row?.artworkUrl100 || row?.artworkUrl60 || ''),
    trackCount: Number(row?.trackCount || 0) || undefined,
    appleMusicUrl: row?.collectionViewUrl || undefined,
    releaseDate: formatChineseDate(releaseRaw) || undefined,
    releaseYear: releaseRaw.length >= 4 ? releaseRaw.slice(0, 4) : undefined,
    artistId: row?.artistId ? String(row.artistId) : undefined,
  };
}

async function fetchAppleArtistProfile(id, nameHint = '', storefront = 'cn') {
  const cc = String(storefront || 'cn').toLowerCase();
  let resolvedId = String(id || '').trim().replace(/^(?:itunes|apple):/i, '');
  const cleanHint = String(nameHint || '').trim();

  if (!/^\d+$/.test(resolvedId) && cleanHint) {
    const found = await fetchItunesJson(
      `https://itunes.apple.com/search?term=${encodeURIComponent(cleanHint)}&media=music&entity=musicArtist&limit=8&country=${cc}`
    );
    const best = selectBestItunesArtistCandidate(found, cleanHint, { allowUnrelatedFallback: true });
    if (best?.artistId) resolvedId = String(best.artistId);
  }
  if (!/^\d+$/.test(resolvedId)) {
    throw new Error('未找到该艺人的 Apple Music 目录信息');
  }

  const [albumsRes, songsRes] = await Promise.allSettled([
    fetchItunesJson(`https://itunes.apple.com/lookup?id=${resolvedId}&entity=album&limit=60&country=${cc}`),
    fetchItunesJson(`https://itunes.apple.com/lookup?id=${resolvedId}&entity=song&limit=40&country=${cc}`),
  ]);
  const albumsRaw = albumsRes.status === 'fulfilled' ? albumsRes.value : [];
  const songsRaw = songsRes.status === 'fulfilled' ? songsRes.value : [];
  if (!albumsRaw.length && !songsRaw.length) {
    throw new Error('未能加载该艺人的目录信息');
  }

  let artistName = cleanHint;
  let genre = null;
  for (const row of [...albumsRaw, ...songsRaw]) {
    if (row?.wrapperType === 'artist') {
      if (row.artistName) artistName = String(row.artistName).trim();
      if (row.primaryGenreName) genre = String(row.primaryGenreName).trim();
      break;
    }
  }
  const allAlbums = albumsRaw
    .filter((r) => r?.wrapperType === 'collection')
    .map((r) => parseItunesAlbumCard(r))
    .filter(Boolean);
  const topSongs = songsRaw
    .filter((r) => r?.wrapperType === 'track' && r?.kind === 'song')
    .map((r) => parseItunesSong(r, cc))
    .filter(Boolean);

  if (!artistName) artistName = topSongs[0]?.artist || allAlbums[0]?.subtitle || '未知艺人';
  if (!genre) {
    genre =
      albumsRaw.find((r) => r?.wrapperType === 'collection')?.primaryGenreName ||
      songsRaw.find((r) => r?.wrapperType === 'track')?.primaryGenreName ||
      null;
  }

  const classified = classifyArtistReleases(allAlbums);
  const heroArt =
    classified.latestRelease?.artworkUrl ||
    classified.albums[0]?.artworkUrl ||
    topSongs[0]?.artworkUrl ||
    '';

  return {
    id: resolvedId,
    backend: 'itunes',
    name: artistName,
    artworkUrl: heroArt,
    originPlace: null,
    birthDate: null,
    genre,
    biography: null,
    latestRelease: classified.latestRelease,
    topSongs: topSongs.slice(0, 30),
    essentialAlbums: classified.essentialAlbums,
    albums: classified.albums,
    singlesAndEPs: classified.singlesAndEPs,
  };
}

async function resolveAppleArtistName(id, storefront = 'cn') {
  const cleanId = String(id || '').trim().replace(/^(?:itunes|apple):/i, '');
  if (!/^\d+$/.test(cleanId)) return null;
  for (const sf of fallbackAppleStorefronts(storefront).slice(0, 3)) {
    try {
      const rows = await fetchItunesJson(
        `https://itunes.apple.com/lookup?id=${cleanId}&entity=album&limit=1&country=${sf}`,
        4500
      );
      const name = String(rows.find((r) => r?.wrapperType === 'artist')?.artistName || '').trim();
      if (name) return name;
    } catch {}
  }
  return null;
}

async function fetchAppleAlbumProfile(id, titleHint = '', artistHint = '', storefront = 'cn') {
  const cc = String(storefront || 'cn').toLowerCase();
  const candidateStorefronts = fallbackAppleStorefronts(cc);
  let resolvedId = String(id || '').trim().replace(/^(?:itunes|apple):/i, '');
  let matchedStorefront = cc;
  const cleanTitle = String(titleHint || '').trim();
  const cleanArtist = String(artistHint || '').trim();

  if (!/^\d+$/.test(resolvedId)) {
    const qOrig = `${cleanTitle} ${cleanArtist}`.trim();
    const qSimp = toSimplifiedChinese(qOrig).trim();
    const queries = qSimp && qSimp !== qOrig ? [qOrig, qSimp] : [qOrig];
    const normTitle = normalizeMatchToken(cleanTitle);
    const normArtist = normalizeMatchToken(cleanArtist);

    outer: for (const sf of candidateStorefronts.slice(0, 4)) {
      for (const q of queries) {
        if (!q) continue;
        let found = [];
        try {
          found = await fetchItunesJson(
            `https://itunes.apple.com/search?term=${encodeURIComponent(q)}&media=music&entity=album&limit=8&country=${sf}`,
            5500
          );
        } catch {
          continue;
        }
        const best =
          found.find((row) => {
            const cn = normalizeMatchToken(row?.collectionName);
            const an = normalizeMatchToken(row?.artistName);
            const titleOk = normTitle && (cn === normTitle || cn.includes(normTitle) || normTitle.includes(cn));
            const artistOk = !normArtist || an === normArtist || an.includes(normArtist) || normArtist.includes(an);
            return titleOk && artistOk;
          }) ||
          (!normArtist
            ? found.find((row) => {
                const cn = normalizeMatchToken(row?.collectionName);
                return normTitle && (cn === normTitle || cn.includes(normTitle));
              })
            : null);
        if (best?.collectionId) {
          resolvedId = String(best.collectionId);
          matchedStorefront = sf;
          break outer;
        }
      }
    }
  }
  if (!/^\d+$/.test(resolvedId)) {
    throw new Error('未找到该专辑的目录信息');
  }

  // 若主区服只返回了 collection 壳（tracks 为空，常见于美区/国区查港台发行专辑如《太陽之子》），自动跨区拉取真实曲目列表
  const lookupOrder = fallbackAppleStorefronts(matchedStorefront).slice(0, 5);
  let rows = [];
  let resolvedStorefront = matchedStorefront;
  let lastErr = null;
  for (const sf of lookupOrder) {
    try {
      const candidateRows = await fetchItunesJson(
        `https://itunes.apple.com/lookup?id=${resolvedId}&entity=song&limit=200&country=${sf}`,
        5500
      );
      if (!candidateRows.length) continue;
      if (candidateRows.some((r) => r?.wrapperType === 'track' && (!r?.kind || r?.kind === 'song'))) {
        rows = candidateRows;
        resolvedStorefront = sf;
        break;
      }
      if (!rows.length) {
        rows = candidateRows;
        resolvedStorefront = sf;
      }
    } catch (err) {
      lastErr = err;
    }
  }
  if (!rows.length) throw lastErr || new Error('未能加载专辑曲目');

  const col = rows.find((r) => r?.wrapperType === 'collection') || {};
  const tracks = rows
    .filter((r) => r?.wrapperType === 'track' && (!r?.kind || r?.kind === 'song'))
    .map((r) => parseItunesSong(r, resolvedStorefront))
    .filter(Boolean);
  const releaseRaw = String(col.releaseDate || '');

  return {
    id: resolvedId,
    backend: 'itunes',
    title: String(col.collectionName || '').trim() || cleanTitle || 'Apple Music 专辑',
    artist: String(col.artistName || '').trim() || cleanArtist || '未知艺人',
    artistId: col.artistId ? String(col.artistId) : undefined,
    artworkUrl: upgradeItunesArtwork(col.artworkUrl100 || col.artworkUrl60 || '') || tracks[0]?.artworkUrl || '',
    genre: col.primaryGenreName ? String(col.primaryGenreName).trim() : null,
    releaseYear: releaseRaw.length >= 4 ? releaseRaw.slice(0, 4) : null,
    releaseDate: formatChineseDate(releaseRaw),
    recordLabel: null,
    copyright: col.copyright ? cleanEditorialText(col.copyright) : null,
    editorialNotes: null,
    isLossless: true,
    isHiRes: false,
    trackCount: Math.max(Number(col.trackCount || 0), tracks.length),
    tracks,
  };
}

async function enrichArtistProfileWithItunes(profile, storefront) {
  if (!profile || profile.backend === 'itunes' || (profile.genre && profile.artworkUrl)) {
    return profile;
  }
  try {
    const cc = String(storefront || 'cn').toLowerCase();
    const rows = await fetchItunesJson(
      `https://itunes.apple.com/search?term=${encodeURIComponent(profile.name)}&media=music&entity=musicArtist&limit=8&country=${cc}`,
      4500
    );
    const hit = selectBestItunesArtistCandidate(rows, profile.name, { allowUnrelatedFallback: false });
    if (hit?.primaryGenreName && !profile.genre) {
      return { ...profile, genre: String(hit.primaryGenreName).trim() };
    }
  } catch {}
  return profile;
}

async function enrichAlbumProfileWithItunes(profile, storefront) {
  if (!profile || profile.backend === 'itunes' || (profile.genre && profile.releaseDate && profile.artworkUrl)) {
    return profile;
  }
  try {
    const cc = String(storefront || 'cn').toLowerCase();
    const q = `${profile.title} ${profile.artist}`.trim();
    const rows = await fetchItunesJson(
      `https://itunes.apple.com/search?term=${encodeURIComponent(q)}&media=music&entity=album&limit=6&country=${cc}`,
      4500
    );
    const normAlbum = normalizeMatchToken(profile.title);
    const normArtist = normalizeMatchToken(profile.artist);
    const hit = rows.find((r) => {
      const cn = normalizeMatchToken(r?.collectionName);
      const an = normalizeMatchToken(r?.artistName);
      const albumOk = normAlbum && (cn === normAlbum || cn.includes(normAlbum) || normAlbum.includes(cn));
      const artistOk = !normArtist || (an && (an === normArtist || an.includes(normArtist) || normArtist.includes(an)));
      return albumOk && artistOk;
    });
    if (!hit) return profile;
    const rawDate = String(hit.releaseDate || '');
    return {
      ...profile,
      genre: profile.genre || (hit.primaryGenreName ? String(hit.primaryGenreName).trim() : null),
      releaseDate: profile.releaseDate || formatChineseDate(rawDate),
      releaseYear: profile.releaseYear || (rawDate.length >= 4 ? rawDate.slice(0, 4) : null),
      artworkUrl: profile.artworkUrl || upgradeItunesArtwork(hit.artworkUrl100 || ''),
    };
  } catch {}
  return profile;
}

function isUsableArtistProfile(p) {
  return Boolean(p && (p.topSongs?.length || p.albums?.length || p.biography));
}

/**
 * 统一歌手资料解析（优先 QQ 音乐完整档案）：
 * 无论从网易云、QQ、酷狗、Apple Music 还是 SMTC 联动点击艺人，
 * 优先统一匹配 QQ 音乐档案（高清写真 / 出生地 / 生日 / 简介 / 完整专辑与热门排行），
 * 仅当 QQ 未收录或无可靠匹配时，平滑回退原平台 → 网易云 → Apple 目录 → 酷狗。
 */
export async function fetchUnifiedArtistProfile(
  { backend = 'netease', id = '', name = '', storefront = 'cn' },
  settings = {}
) {
  const b = String(backend || 'netease').toLowerCase();
  const neCookie = settings.neteaseCookie || '';
  const qqCookie = settings.qqCookie || '';
  const cleanName = String(name || '').trim();
  const isAppleOrigin = b === 'itunes' || b === 'apple_music';

  // 1) 来源本身就是 QQ：直接按 mid / name 拉取 QQ 完整档案，失败再跨源兜底
  if (b === 'qq') {
    try {
      const qqDirect = await fetchQqArtistProfile(id, cleanName, qqCookie);
      if (isUsableArtistProfile(qqDirect)) {
        return await enrichArtistProfileWithItunes(qqDirect, storefront);
      }
    } catch (err) {
      if (!cleanName) throw err;
    }
  }

  // 2) 解析用于统一对齐的歌手名（若调用方仅传了非 QQ 的数字 ID 而未传 name，先反查一次原平台拿到名字）
  let lookupName = cleanName;
  let nativeProfile = null;
  let nativeErr = null;

  if (!lookupName && id) {
    if (isAppleOrigin) {
      lookupName = (await resolveAppleArtistName(id, storefront)) || '';
    } else if (b === 'netease') {
      try {
        nativeProfile = await fetchNeteaseArtistProfile(id, '', neCookie);
        lookupName = String(nativeProfile?.name || '').trim();
      } catch (err) {
        nativeErr = err;
      }
    } else if (b === 'kugou') {
      try {
        nativeProfile = await fetchKugouArtistProfile(id, '');
        lookupName = String(nativeProfile?.name || '').trim();
      } catch (err) {
        nativeErr = err;
      }
    }
  }

  // 3) 统一优先匹配 QQ 音乐完整艺人档案（严格别名对齐，不误匹配同名无关艺人）
  if (b !== 'qq' && lookupName) {
    try {
      const qqUnified = await fetchQqArtistProfile('', lookupName, qqCookie, {
        requireReliableMatch: true,
      });
      if (isUsableArtistProfile(qqUnified)) {
        if (nativeProfile) {
          if (!qqUnified.artworkUrl && nativeProfile.artworkUrl) {
            qqUnified.artworkUrl = nativeProfile.artworkUrl;
          }
          if (!qqUnified.biography && nativeProfile.biography) {
            qqUnified.biography = nativeProfile.biography;
          }
        }
        return await enrichArtistProfileWithItunes(qqUnified, storefront);
      }
    } catch {
      // QQ 未收录该小众艺人或网络异常 -> 平滑回退原平台与其余音源
    }
  }

  // 4) QQ 无可靠命中：优先使用原平台精确档案（保证网易云/酷狗/Apple 独占或小众艺人完整可用）
  const simplifiedName = toSimplifiedChinese(lookupName) || lookupName;
  if (isUsableArtistProfile(nativeProfile)) {
    return await enrichArtistProfileWithItunes(nativeProfile, storefront);
  }

  const fallbackAttempts = [];
  if (b === 'netease' && (id || cleanName)) {
    fallbackAttempts.push(() => fetchNeteaseArtistProfile(id, cleanName || lookupName, neCookie));
  } else if (b === 'kugou' && (id || cleanName)) {
    fallbackAttempts.push(() => fetchKugouArtistProfile(id, cleanName || lookupName));
  } else if (isAppleOrigin && (id || lookupName)) {
    fallbackAttempts.push(async () => {
      const appleRes = await fetchAppleArtistProfile(id, lookupName || cleanName, storefront);
      const enrichName = toSimplifiedChinese(appleRes.name || simplifiedName) || simplifiedName;
      if (enrichName && (!appleRes.artworkUrl || !appleRes.biography)) {
        try {
          const neRes = await fetchNeteaseArtistProfile('', enrichName, neCookie);
          if (neRes?.artworkUrl) appleRes.artworkUrl = neRes.artworkUrl;
          if (neRes?.biography && !appleRes.biography) appleRes.biography = neRes.biography;
        } catch {}
      }
      return appleRes;
    });
  }

  // 5) 最终跨源保底链：网易云 -> Apple 目录 -> 酷狗
  if (simplifiedName) {
    if (b !== 'netease') {
      fallbackAttempts.push(() => fetchNeteaseArtistProfile('', simplifiedName, neCookie));
    }
    if (!isAppleOrigin) {
      fallbackAttempts.push(() => fetchAppleArtistProfile('', lookupName || simplifiedName, storefront));
    }
    if (b !== 'kugou') {
      fallbackAttempts.push(() => fetchKugouArtistProfile('', simplifiedName));
    }
  }

  let lastErr = nativeErr;
  for (const fn of fallbackAttempts) {
    try {
      const cand = await fn();
      if (isUsableArtistProfile(cand)) {
        return await enrichArtistProfileWithItunes(cand, storefront);
      }
    } catch (err) {
      lastErr = err;
    }
  }

  throw lastErr || new Error('未找到该艺人信息');
}

export async function fetchUnifiedAlbumProfile(
  { backend = 'netease', id = '', title = '', artist = '', storefront = 'cn' },
  settings = {}
) {
  const b = String(backend || 'netease').toLowerCase();
  const neCookie = settings.neteaseCookie || '';
  const qqCookie = settings.qqCookie || '';
  const cleanTitle = String(title || '').trim();
  const cleanArtist = String(artist || '').trim();

  if (b === 'smtc' || b === 'local' || b === 'unknown' || b === '') {
    const attempts = [
      () => fetchQqAlbumProfile('', cleanTitle, cleanArtist, qqCookie),
      () => fetchNeteaseAlbumProfile('', cleanTitle, cleanArtist, neCookie),
      () => fetchAppleAlbumProfile('', cleanTitle, cleanArtist, storefront),
    ];
    let lastErr = null;
    for (const fn of attempts) {
      try {
        const res = await fn();
        if (res && res.tracks?.length) {
          return await enrichAlbumProfileWithItunes(res, storefront);
        }
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr || new Error('未找到该专辑信息');
  }

  let profile;
  if (b === 'qq') {
    profile = await fetchQqAlbumProfile(id, cleanTitle, cleanArtist, qqCookie);
  } else if (b === 'kugou') {
    try {
      profile = await fetchKugouAlbumProfile(id, cleanTitle, cleanArtist);
    } catch (err) {
      if (cleanTitle) {
        let recovered = null;
        for (const fn of [
          () => fetchQqAlbumProfile('', cleanTitle, cleanArtist, qqCookie),
          () => fetchNeteaseAlbumProfile('', cleanTitle, cleanArtist, neCookie),
        ]) {
          try {
            const cand = await fn();
            if (cand && cand.tracks?.length) {
              recovered = cand;
              break;
            }
          } catch {}
        }
        if (recovered) {
          profile = recovered;
        } else {
          throw err;
        }
      } else {
        throw err;
      }
    }
  } else if (b === 'itunes' || b === 'apple_music') {
    const simplifiedTitle = toSimplifiedChinese(cleanTitle) || cleanTitle;
    const simplifiedArtist = toSimplifiedChinese(cleanArtist) || cleanArtist;
    try {
      profile = await fetchAppleAlbumProfile(id, cleanTitle, cleanArtist, storefront);
      // Streaming-only Apple Music albums often omit tracks from public iTunes lookup;
      // seamlessly backfill full tracklist & editorial notes from QQ / NetEase using Simplified Chinese title.
      if (!profile.tracks || profile.tracks.length === 0) {
        const qTitle = toSimplifiedChinese(profile.title || simplifiedTitle) || simplifiedTitle;
        const qArtist = toSimplifiedChinese(profile.artist || simplifiedArtist) || simplifiedArtist;
        let mirror = null;
        for (const fn of [
          () => fetchQqAlbumProfile('', qTitle, qArtist, qqCookie),
          () => fetchNeteaseAlbumProfile('', qTitle, qArtist, neCookie),
        ]) {
          try {
            const cand = await fn();
            if (cand && cand.tracks && cand.tracks.length > 0) {
              mirror = cand;
              break;
            }
          } catch {}
        }
        if (mirror) {
          profile = {
            ...profile,
            tracks: mirror.tracks,
            trackCount: Math.max(profile.trackCount || 0, mirror.tracks.length),
            editorialNotes: profile.editorialNotes || mirror.editorialNotes,
            recordLabel: profile.recordLabel || mirror.recordLabel,
            copyright: profile.copyright || mirror.copyright,
            genre: profile.genre || mirror.genre,
            releaseDate: profile.releaseDate || mirror.releaseDate,
            releaseYear: profile.releaseYear || mirror.releaseYear,
            artworkUrl: profile.artworkUrl || mirror.artworkUrl,
            isHiRes: profile.isHiRes || mirror.isHiRes,
            isLossless: profile.isLossless || mirror.isLossless,
          };
        }
      }
    } catch (err) {
      if (simplifiedTitle) {
        try {
          profile = await fetchQqAlbumProfile('', simplifiedTitle, simplifiedArtist, qqCookie);
        } catch {
          profile = await fetchNeteaseAlbumProfile('', simplifiedTitle, simplifiedArtist, neCookie);
        }
      } else {
        throw err;
      }
    }
  } else {
    profile = await fetchNeteaseAlbumProfile(id, cleanTitle, cleanArtist, neCookie);
  }

  return await enrichAlbumProfileWithItunes(profile, storefront);
}
