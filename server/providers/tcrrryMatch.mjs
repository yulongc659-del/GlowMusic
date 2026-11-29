/*
 * Candidate search, recording identity scoring, and iTunes catalog lookup.
 * Adapted from Zennmn/MuiscPlus (tcrrryLyricsMatch.js & tcrrryLyricsIdentity.js)
 * for Node.js 24 without browser-only dependencies.
 */

const MIN_ACCEPTABLE_SCORE = 50;
const ITUNES_SEARCH_ENDPOINT = 'https://itunes.apple.com/search';
const IDENTITY_CACHE_LIMIT = 200;
const identityCache = new Map();

const text = (value) => (typeof value === 'string' ? value : '');
const hasText = (value) => typeof value === 'string' && value.length <= 512 && value.trim().length > 0;

function artistText(value) {
  if (Array.isArray(value)) {
    return value.map((item) => text(item?.name) || text(item)).filter(Boolean).join(', ');
  }
  return text(value?.name) || text(value);
}

function durationMs(item = {}) {
  const explicit = Number(item.durationMs);
  if (Number.isFinite(explicit) && explicit > 0) return explicit;
  const seconds = Number(item.duration);
  return Number.isFinite(seconds) && seconds > 0 ? Math.round(seconds * 1000) : 0;
}

function sourceIndex(candidate, fallback) {
  const value = candidate?.searchIndex;
  return Number.isSafeInteger(value) && value >= 0 ? value : fallback;
}

function equalSets(first, second) {
  return first.size === second.size && [...first].every((value) => second.has(value));
}

export function normalize(value) {
  return text(value)
    .normalize('NFKC')
    .toLowerCase()
    .replace(/[（(\[].*?(live|remaster|版|伴奏|纯音乐|翻唱).*?[）)\]]/giu, '')
    .replace(/[^\p{L}\p{N}]/gu, '');
}

function titleIdentityKey(value) {
  const alphanumeric = normalize(value);
  if (alphanumeric) return alphanumeric;
  return text(value).normalize('NFKC').toLowerCase().replace(/\s+/gu, '');
}

export function versionTags(value) {
  const normalized = text(value).normalize('NFKC').toLowerCase();
  const tags = new Set();
  if (/\blive\b|现场|現場|演唱会|演唱會|ライヴ|ライブ/u.test(normalized)) tags.add('live');
  if (/instrumental|伴奏|纯音乐|純音楽|純音樂|off\s*vocal/u.test(normalized)) tags.add('instrumental');
  if (/remix|混音|リミックス/u.test(normalized)) tags.add('remix');
  if (/acoustic|不插电|不插電|アコースティック/u.test(normalized)) tags.add('acoustic');
  if (/karaoke|カラオケ/u.test(normalized)) tags.add('karaoke');
  if (/\bcover\b|翻唱|翻奏/u.test(normalized)) tags.add('cover');
  if (/\bdj\b|加速|降调|降調|慢速|sped\s*up|slowed/u.test(normalized)) tags.add('alt');
  return tags;
}

export function coreTitle(value) {
  return text(value)
    .replace(/\s*[（(][^）)]*[）)]\s*/gu, ' ')
    .replace(/\s*[【\[].*?[】\]]\s*/gu, ' ')
    .replace(/\s*(?:-|\/)?\s*(?:feat\.?|ft\.?|with)\s+.+$/giu, ' ')
    .trim();
}

function editDistance(first, second) {
  const left = Array.from(text(first));
  const right = Array.from(text(second));
  let previous = Array.from({ length: right.length + 1 }, (_, index) => index);
  for (let i = 0; i < left.length; i += 1) {
    const current = [i + 1];
    for (let j = 0; j < right.length; j += 1) {
      current[j + 1] = Math.min(
        current[j] + 1,
        previous[j + 1] + 1,
        previous[j] + (left[i] === right[j] ? 0 : 1)
      );
    }
    previous = current;
  }
  return previous[right.length];
}

function commonPrefixRatio(first, second) {
  const left = text(first);
  const right = text(second);
  const limit = Math.min(left.length, right.length);
  let same = 0;
  while (same < limit && left[same] === right[same]) same += 1;
  return same / Math.max(left.length, right.length);
}

export function textSimilarity(first, second) {
  if (!hasText(first) || !hasText(second)) return 0;
  const left = normalize(first);
  const right = normalize(second);
  if (!left || !right) return 0;
  if (left === right) return 1;
  if (left.includes(right) || right.includes(left)) {
    return Math.min(left.length, right.length) / Math.max(left.length, right.length);
  }
  return 1 - editDistance(left, right) / Math.max(left.length, right.length);
}

function containsCjk(value) {
  return /[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]/u.test(text(value));
}

function durationScore(expectedMs, candidateMs) {
  if (expectedMs <= 0 || candidateMs <= 0) return 0;
  const delta = Math.abs(expectedMs - candidateMs);
  if (delta <= 3000) return 14;
  if (delta <= 8000) return 8;
  if (delta <= 15000) return 3;
  if (delta <= 30000) return -8;
  return -30;
}

function splitArtistTokens(value) {
  return text(value)
    .normalize('NFKC')
    .split(/\s+(?:feat\.?|ft\.?|featuring|with|x)\s+|[、,;\/&\\]/iu)
    .map(normalize)
    .filter(Boolean);
}

function artistsCompatible(wantedArtist, foundArtist, rawWanted, rawFound) {
  if (!wantedArtist || !foundArtist) return true;
  if (wantedArtist === foundArtist) return true;
  if (foundArtist.includes(wantedArtist) || wantedArtist.includes(foundArtist)) return true;
  const wTokens = splitArtistTokens(rawWanted);
  const fTokens = splitArtistTokens(rawFound);
  return wTokens.some((wt) =>
    wt.length >= 2 && fTokens.some((ft) => ft === wt || ft.includes(wt) || wt.includes(ft))
  );
}

function matchScore(track, artist, candidateTrack, candidateArtist) {
  const wantedTrack = normalize(track);
  const foundTrack = normalize(candidateTrack);
  const wantedArtist = normalize(artist);
  const foundArtist = normalize(candidateArtist);
  if (!wantedTrack || !foundTrack) return 0;
  if (wantedArtist && foundArtist && !artistsCompatible(wantedArtist, foundArtist, artist, candidateArtist)) {
    return 0;
  }

  const titlePoints =
    wantedTrack === foundTrack
      ? 80
      : wantedTrack.length >= 4 && (foundTrack.includes(wantedTrack) || wantedTrack.includes(foundTrack))
        ? 62
        : commonPrefixRatio(wantedTrack, foundTrack) >= 0.72
          ? 50
          : 0;
  const artistPoints = !wantedArtist
    ? 12
    : wantedArtist === foundArtist
      ? 20
      : artistsCompatible(wantedArtist, foundArtist, artist, candidateArtist)
        ? 17
        : 0;
  return titlePoints + artistPoints;
}

function platformMatchScore(track, artist, candidateTrack, candidateArtist, expectedMs, candidateMs) {
  const strict = matchScore(track, artist, candidateTrack, candidateArtist);
  const bonus = durationScore(expectedMs, candidateMs);
  if (strict >= MIN_ACCEPTABLE_SCORE) return strict + bonus;

  const wantedTitle = titleIdentityKey(track);
  const foundTitle = titleIdentityKey(candidateTrack);
  const titleExact = !!wantedTitle && wantedTitle === foundTitle;
  const durationReliable = expectedMs > 0 && candidateMs > 0 && Math.abs(expectedMs - candidateMs) <= 10000;
  if (!durationReliable) return strict;
  if (titleExact && textSimilarity(artist, candidateArtist) >= 0.55) return 86 + bonus;
  return strict;
}

function rankedSearchFallbackScore(
  searchTitle,
  artist,
  candidateTitle,
  candidateArtist,
  expectedMs,
  candidateMs,
  index,
  blocked
) {
  if (expectedMs <= 0 || candidateMs <= 0) return 0;
  if (Math.abs(expectedMs - candidateMs) > 6000) return 0;

  const wantedTitle = titleIdentityKey(searchTitle);
  const foundTitle = titleIdentityKey(candidateTitle);
  const titleExact = !!wantedTitle && wantedTitle === foundTitle;
  const wantedArtist = normalize(artist);
  const foundArtist = normalize(candidateArtist);
  const artistStrong =
    !!wantedArtist &&
    !!foundArtist &&
    (artistsCompatible(wantedArtist, foundArtist, artist, candidateArtist) ||
      textSimilarity(artist, candidateArtist) >= 0.58);
  const bonus = durationScore(expectedMs, candidateMs);

  if (titleExact && index <= 6 && (artistStrong || !(containsCjk(artist) && containsCjk(candidateArtist)))) {
    return 82 + bonus - Math.min(index, 6);
  }
  if (!blocked && artistStrong && index <= 2 && !(containsCjk(searchTitle) && containsCjk(candidateTitle))) {
    return 84 + bonus - index;
  }
  return 0;
}

function matchesLocalizedRelease(track, artist, candidateTrack, candidateArtist, expectedMs, candidateMs) {
  if (durationScore(expectedMs, candidateMs) < 12) return false;

  const [base, localized] = [track, candidateTrack]
    .map((value) =>
      value
        .normalize('NFKC')
        .trim()
        .replace(/(?:\s*\(\s*(?:feat|ft)\.?\s+[^()]+\)|\s+(?:feat|ft)\.?\s+[^()]+)$/iu, '')
        .trim()
        .replace(/\s+/gu, ' ')
        .toLowerCase()
    )
    .sort((first, second) => first.length - second.length);
  if (!/\p{Script=Latin}/u.test(base) || containsCjk(base) || normalize(base).length < 6) return false;

  const subtitle = /^(.+?)[ :–—-]+(\p{Script=Han}{2,}(?: \p{Script=Han}+)*)$/u.exec(localized);
  if (
    !subtitle ||
    subtitle[1] !== base ||
    /版|翻唱|重录|重錄|重制|重製|改编|改編|加速|减速|減速|降速|剪辑|剪輯/u.test(subtitle[2])
  ) {
    return false;
  }

  const artistNames = (value) => value.normalize('NFKC').split(/[,、;\/]|\s+&\s+/u).map(normalize);
  const creditedArtists = new Set(artistNames(artist));
  return artistNames(candidateArtist).some((name) => name.length >= 4 && creditedArtists.has(name));
}

function searchTrackVariants(track) {
  const original = text(track).trim();
  const simplified = coreTitle(original);
  return [...new Set([original, simplified].filter(Boolean))];
}

export function tcrrrySearchPlans(song = {}) {
  const title = text(song.title).trim();
  const artist = artistText(song.artist).trim();
  if (!hasText(title) || artist.length > 512) return [];
  const variants = searchTrackVariants(title);
  const plans = variants.map((variant) => ({
    query: `${variant} ${artist}`.trim(),
    title: variant,
    includesArtist: !!artist,
  }));
  if (artist) {
    plans.push(...variants.map((variant) => ({ query: variant, title: variant, includesArtist: false })));
  }
  return [...new Map(plans.map((plan) => [plan.query, plan])).values()];
}

export function rankTcrrryCandidates(song = {}, candidates = [], options = {}) {
  if (!Array.isArray(candidates) || !hasText(song.title)) return [];
  const artist = artistText(song.artist);
  if (artist.length > 512) return [];
  const expectedMs = durationMs(song);
  const searchTitle = hasText(options.searchTitle) ? options.searchTitle : song.title;
  const originalKey = normalize(song.title);
  const variantChanged = normalize(searchTitle) !== originalKey;
  const allowRankFallback = options.allowRankFallback !== false;
  const blocked = options.manual === true;
  const requiredVersions = versionTags(song.title);

  const ranked = [];
  candidates.forEach((candidate, position) => {
    if (!candidate || !hasText(candidate.title)) return;
    if (!equalSets(requiredVersions, versionTags(candidate.title))) return;
    const candidateArtist = artistText(candidate.artist);
    if (candidateArtist.length > 512) return;
    const candidateMs = durationMs(candidate);
    // Reject obvious duration mismatches (> 18s off when both durations are known)
    if (expectedMs > 15000 && candidateMs > 15000 && Math.abs(expectedMs - candidateMs) > 18000) return;

    const index = sourceIndex(candidate, position);
    const originalScore = platformMatchScore(
      song.title,
      artist,
      candidate.title,
      candidateArtist,
      expectedMs,
      candidateMs
    );
    const variantScore = variantChanged
      ? platformMatchScore(searchTitle, artist, candidate.title, candidateArtist, expectedMs, candidateMs)
      : originalScore;
    const rankScore = allowRankFallback
      ? rankedSearchFallbackScore(
          searchTitle,
          artist,
          candidate.title,
          candidateArtist,
          expectedMs,
          candidateMs,
          index,
          blocked
        )
      : 0;
    let score = Math.max(originalScore, variantScore, rankScore);
    if (
      score < MIN_ACCEPTABLE_SCORE &&
      matchesLocalizedRelease(song.title, artist, candidate.title, candidateArtist, expectedMs, candidateMs)
    ) {
      score = 88;
    }
    if (score < MIN_ACCEPTABLE_SCORE) return;
    ranked.push({ ...candidate, searchIndex: index, matchScore: score });
  });

  return ranked.sort(
    (first, second) => second.matchScore - first.matchScore || first.searchIndex - second.searchIndex
  );
}

export function sameTcrrryRecording(first = {}, second = {}) {
  const firstArtist = artistText(first.artist);
  const secondArtist = artistText(second.artist);
  const firstMs = durationMs(first);
  const secondMs = durationMs(second);
  return (
    titleIdentityKey(first.title) === titleIdentityKey(second.title) &&
    !!normalize(firstArtist) &&
    normalize(firstArtist) === normalize(secondArtist) &&
    equalSets(versionTags(first.title), versionTags(second.title)) &&
    firstMs > 0 &&
    secondMs > 0 &&
    Math.abs(firstMs - secondMs) <= 3000
  );
}

/**
 * Look up Apple Music track IDs & localized metadata via public iTunes Search API.
 * Used to match LunaBeat / Zennmn/am-lyrics by exact Apple Music track IDs and
 * bridge Simplified/Traditional/Japanese/English catalog titles.
 */
export async function lookupItunesTrack(requestJSON, song = {}, signal) {
  const title = text(song?.title).trim();
  const artist = artistText(song?.artist).trim();
  const album = text(song?.album).trim();
  const expectedDurationMs = durationMs(song);
  if (!hasText(title)) return null;

  const cacheKey = [title, artist, album, String(Math.trunc(expectedDurationMs / 2000))]
    .map(normalize)
    .join('\u0000');
  if (identityCache.has(cacheKey)) return identityCache.get(cacheKey);

  const storefronts = [
    { country: 'cn', lang: 'zh_cn' },
    { country: 'us', lang: 'en_us' },
  ];

  const appleIds = new Set();
  let bestMatch = null;
  let bestScore = 0;

  for (const sf of storefronts) {
    if (signal?.aborted) break;
    try {
      const query = `${coreTitle(title) || title} ${artist}`.trim();
      const url = `${ITUNES_SEARCH_ENDPOINT}?${new URLSearchParams({
        term: query,
        media: 'music',
        entity: 'song',
        limit: '15',
        country: sf.country,
        lang: sf.lang,
      })}`;
      const root = await requestJSON(url, { signal, timeoutMs: 2800, headers: { Accept: 'application/json' } });
      if (!Array.isArray(root?.results)) continue;

      const inputVersions = versionTags(title);
      root.results.forEach((cand, idx) => {
        if (cand?.kind !== 'song' || !cand?.trackId) return;
        const cTitle = text(cand.trackName);
        const cArtist = text(cand.artistName);
        const cAlbum = text(cand.collectionName);
        const cMs = Number(cand.trackTimeMillis) || 0;

        if (!equalSets(inputVersions, versionTags(cTitle))) return;
        if (expectedDurationMs > 10000 && cMs > 10000 && Math.abs(expectedDurationMs - cMs) > 12000) {
          return;
        }

        const tSim = textSimilarity(coreTitle(title) || title, coreTitle(cTitle) || cTitle);
        const aSim = artist ? textSimilarity(artist, cArtist) : 0.7;
        const albSim = album && cAlbum ? textSimilarity(album, cAlbum) : 0;
        const durBonus = expectedDurationMs > 0 && cMs > 0 ? durationScore(expectedDurationMs, cMs) : 0;

        if (tSim < 0.65) return;
        if (artist && aSim < 0.45 && !artistsCompatible(normalize(artist), normalize(cArtist), artist, cArtist)) {
          return;
        }

        const score = tSim * 50 + aSim * 25 + albSim * 15 + durBonus + Math.max(0, 8 - idx);
        if (score >= 58) {
          appleIds.add(String(cand.trackId));
          if (score > bestScore) {
            bestScore = score;
            bestMatch = {
              appleMusicId: String(cand.trackId),
              title: cTitle,
              artist: cArtist,
              album: cAlbum,
              duration: cMs > 0 ? cMs / 1000 : song.duration || 0,
            };
          }
        }
      });
      if (bestScore >= 82) break;
    } catch {
      // ignore storefront failure
    }
  }

  const result = bestMatch
    ? { ...bestMatch, appleMusicIds: [...appleIds] }
    : appleIds.size > 0
      ? { appleMusicId: [...appleIds][0], appleMusicIds: [...appleIds] }
      : null;

  if (identityCache.size >= IDENTITY_CACHE_LIMIT) {
    identityCache.delete(identityCache.keys().next().value);
  }
  identityCache.set(cacheKey, result);
  return result;
}
