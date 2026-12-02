/*
 * Candidate search, recording identity scoring, and iTunes catalog lookup.
 * Adapted from Zennmn/MuiscPlus (tcrrryLyricsMatch.js & tcrrryLyricsIdentity.js)
 * for Node.js 24 without browser-only dependencies.
 */

import * as OpenCC from 'opencc-js';

const MIN_ACCEPTABLE_SCORE = 50;
const ITUNES_SEARCH_ENDPOINT = 'https://itunes.apple.com/search';
const ITUNES_LOOKUP_ENDPOINT = 'https://itunes.apple.com/lookup';
const IDENTITY_CACHE_LIMIT = 200;
const identityCache = new Map();

const convertHK2S = OpenCC.Converter({ from: 'hk', to: 'cn' });
const convertT2S = OpenCC.Converter({ from: 't', to: 'cn' });

const text = (value) => (typeof value === 'string' ? value : '');
const hasText = (value) => typeof value === 'string' && value.length <= 512 && value.trim().length > 0;

export function toSimplifiedChinese(value) {
  const raw = text(value);
  if (!raw || !/[\u3400-\u9fff]/u.test(raw)) return raw;
  return convertT2S(convertHK2S(raw));
}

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
  return toSimplifiedChinese(text(value))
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

const TIMING_SHIFT_EDITION_TAGS = [
  'live',
  '现场',
  '演唱会',
  '音乐节',
  'concert',
  'remix',
  '伴奏',
  'instrumental',
  'karaoke',
  'off vocal',
  'less vocal',
  'backing track',
  'cover',
  '翻唱',
  'acoustic',
  'unplugged',
  'demo',
  'radio edit',
  'extended',
  'tv size',
  'tv-size',
  'tv ver',
  'short ver',
  'movie ver',
  'sped up',
  'slowed',
  '加快',
  '慢速',
  'dj版',
  'dj ',
  'nightcore',
  '1.2x',
  '0.8x',
  '片段',
  '串烧',
  '铃声',
  '纯享',
];

const BRACKET_EDITION_KEYWORDS = [
  ...TIMING_SHIFT_EDITION_TAGS,
  'remaster',
  'original',
  'deluxe',
  'version',
  'ver',
  'edit',
  'mix',
  '重生版',
  '重制',
];

function isAsciiAlnum(ch) {
  if (!ch) return false;
  const code = ch.charCodeAt(0);
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

/**
 * Word-boundary-aware edition keyword matcher so ASCII tags ("demo", "cover", "live", "mix")
 * never false-positive inside normal words ("Demon Slayer", "Discovery", "Deliver", "Alive"),
 * while still matching "(Live)", "Live版", "2021 Remastered", "TV Version", and CJK tags ("现场").
 */
export function containsEditionKeyword(haystackLower, kw) {
  if (!haystackLower || !kw) return false;
  const checkLeft = isAsciiAlnum(kw[0]);
  const checkRight = isAsciiAlnum(kw[kw.length - 1]);

  let from = 0;
  while (from <= haystackLower.length - kw.length) {
    const start = haystackLower.indexOf(kw, from);
    if (start < 0) break;
    from = start + 1;
    const end = start + kw.length;
    const leftOk = !checkLeft || start === 0 || !isAsciiAlnum(haystackLower[start - 1]);
    if (!leftOk) continue;

    let rightOk = false;
    if (!checkRight || end === haystackLower.length || !isAsciiAlnum(haystackLower[end])) {
      rightOk = true;
    } else if (kw === 'remaster' && haystackLower.startsWith('ed', end)) {
      rightOk = end + 2 === haystackLower.length || !isAsciiAlnum(haystackLower[end + 2]);
    } else if (kw.endsWith(' ver') && haystackLower.startsWith('sion', end)) {
      rightOk = end + 4 === haystackLower.length || !isAsciiAlnum(haystackLower[end + 4]);
    }
    if (rightOk) return true;
  }
  return false;
}

/**
 * Returns true if candidateMeta carries a live/remix/cover/instrumental/TV-size/sped-up tag
 * that is NOT present on the playing track's title or album (bidirectional timing-shift guard).
 */
export function hasMismatchedEditionTag(trackTitle, trackAlbum, candidateMeta) {
  const refLow = toSimplifiedChinese(`${text(trackTitle)} ${text(trackAlbum)}`).normalize('NFKC').toLowerCase();
  const candLow = toSimplifiedChinese(text(candidateMeta)).normalize('NFKC').toLowerCase();
  return TIMING_SHIFT_EDITION_TAGS.some(
    (tag) => containsEditionKeyword(candLow, tag) && !containsEditionKeyword(refLow, tag)
  );
}

/**
 * Strips balanced (...), [...], 【...】, （...） non-edition noise (e.g. "(feat. X)", "[Explicit]")
 * while preserving bracketed segments that contain genuine edition keywords (e.g. "(Live)", "(TV Size)").
 */
export function stripNonEditionBrackets(raw) {
  const chars = Array.from(toSimplifiedChinese(text(raw)).trim().normalize('NFKC').toLowerCase());
  const pairs = { '(': ')', '[': ']', '【': '】', '（': '）', '［': '］' };
  let out = '';
  let i = 0;
  while (i < chars.length) {
    const closeCh = pairs[chars[i]];
    if (closeCh) {
      const openCh = chars[i];
      let depth = 1;
      let j = i + 1;
      let matched = -1;
      while (j < chars.length) {
        if (chars[j] === openCh) depth += 1;
        else if (chars[j] === closeCh) {
          depth -= 1;
          if (depth === 0) {
            matched = j;
            break;
          }
        }
        j += 1;
      }
      if (matched > i) {
        const interior = chars.slice(i + 1, matched).join('');
        const isEdition = BRACKET_EDITION_KEYWORDS.some((kw) => containsEditionKeyword(interior, kw));
        if (isEdition) {
          out += chars.slice(i, matched + 1).join('');
        }
        i = matched + 1;
        continue;
      }
    }
    out += chars[i];
    i += 1;
  }
  return out.replace(/\s+/g, ' ').trim();
}

export function versionTags(value) {
  const normalized = toSimplifiedChinese(text(value)).normalize('NFKC').toLowerCase();
  const tags = new Set();
  if (
    containsEditionKeyword(normalized, 'live') ||
    containsEditionKeyword(normalized, 'concert') ||
    /现场|演唱会|音乐节|ライヴ|ライブ/u.test(normalized)
  ) {
    tags.add('live');
  }
  if (
    containsEditionKeyword(normalized, 'instrumental') ||
    containsEditionKeyword(normalized, 'off vocal') ||
    containsEditionKeyword(normalized, 'less vocal') ||
    containsEditionKeyword(normalized, 'backing track') ||
    /伴奏|纯音乐|純音楽|纯伴奏/u.test(normalized)
  ) {
    tags.add('instrumental');
  }
  if (containsEditionKeyword(normalized, 'remix') || /混音|リミックス/u.test(normalized)) {
    tags.add('remix');
  }
  if (
    containsEditionKeyword(normalized, 'acoustic') ||
    containsEditionKeyword(normalized, 'unplugged') ||
    /不插电|アコースティック/u.test(normalized)
  ) {
    tags.add('acoustic');
  }
  if (containsEditionKeyword(normalized, 'karaoke') || /カラオケ/u.test(normalized)) {
    tags.add('karaoke');
  }
  if (containsEditionKeyword(normalized, 'cover') || /翻唱|翻奏/u.test(normalized)) {
    tags.add('cover');
  }
  if (
    containsEditionKeyword(normalized, 'tv size') ||
    containsEditionKeyword(normalized, 'tv-size') ||
    containsEditionKeyword(normalized, 'tv ver') ||
    containsEditionKeyword(normalized, 'short ver') ||
    containsEditionKeyword(normalized, 'movie ver') ||
    containsEditionKeyword(normalized, 'radio edit') ||
    containsEditionKeyword(normalized, 'extended') ||
    containsEditionKeyword(normalized, 'demo')
  ) {
    tags.add('cut');
  }
  if (
    containsEditionKeyword(normalized, 'dj') ||
    containsEditionKeyword(normalized, 'dj版') ||
    containsEditionKeyword(normalized, 'sped up') ||
    containsEditionKeyword(normalized, 'slowed') ||
    containsEditionKeyword(normalized, 'nightcore') ||
    containsEditionKeyword(normalized, '1.2x') ||
    containsEditionKeyword(normalized, '0.8x') ||
    /加速|加快|降调|慢速|片段|串烧|铃声|纯享/u.test(normalized)
  ) {
    tags.add('alt');
  }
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

  const crossScriptArtist = containsCjk(artist) !== containsCjk(candidateArtist);
  if (titleExact && index <= 6 && (artistStrong || crossScriptArtist)) {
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
  const simplifiedText = toSimplifiedChinese(original);
  const core = coreTitle(original);
  const simplifiedCore = toSimplifiedChinese(core);
  return [...new Set([simplifiedText, original, simplifiedCore, core].filter(Boolean))];
}

export function tcrrrySearchPlans(song = {}) {
  const title = text(song.title).trim();
  const rawArtist = artistText(song.artist).trim();
  const artist = toSimplifiedChinese(rawArtist);
  if (!hasText(title) || rawArtist.length > 512) return [];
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
    if (hasMismatchedEditionTag(song.title, song.album || '', `${candidate.title} ${candidate.album || ''}`)) {
      return;
    }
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
 * Resolve an English/romanized artist name (e.g. "Zheng Runze", "Jay Chou", "Faye Wong")
 * to its official Simplified Chinese name on Apple Music CN/HK catalog.
 */
async function resolveChineseArtistName(requestJSON, artist, signal) {
  if (!hasText(artist) || containsCjk(artist) || signal?.aborted) return '';
  try {
    const searchUrl = `${ITUNES_SEARCH_ENDPOINT}?${new URLSearchParams({
      term: artist,
      media: 'music',
      entity: 'musicArtist',
      limit: '5',
      country: 'us',
      lang: 'en_us',
    })}`;
    const searchRoot = await requestJSON(searchUrl, {
      signal,
      timeoutMs: 2500,
      headers: { Accept: 'application/json' },
    });
    const wanted = normalize(artist);
    const matchedArtists = (searchRoot?.results || []).filter(
      (a) =>
        a?.artistId &&
        (normalize(a.artistName) === wanted ||
          artistsCompatible(wanted, normalize(a.artistName), artist, a.artistName))
    );
    const artistIds = matchedArtists.slice(0, 3).map((a) => String(a.artistId));
    if (!artistIds.length) return '';

    for (const [country, lang] of [
      ['cn', 'zh_cn'],
      ['hk', 'zh_cn'],
    ]) {
      if (signal?.aborted) break;
      const luUrl = `${ITUNES_LOOKUP_ENDPOINT}?${new URLSearchParams({
        id: artistIds.join(','),
        country,
        lang,
      })}`;
      const luRoot = await requestJSON(luUrl, {
        signal,
        timeoutMs: 2500,
        headers: { Accept: 'application/json' },
      });
      const hit = (luRoot?.results || []).find((r) => containsCjk(r?.artistName));
      if (hit?.artistName) return toSimplifiedChinese(hit.artistName);
    }
  } catch {
    // ignore artist lookup failure
  }
  return '';
}

/**
 * Given Apple Music track IDs (often from US/English Windows Apple Music),
 * query iTunes /lookup on CN (fallback HK) to recover official Chinese trackName & artistName.
 */
async function localizeTrackIdsToChinese(requestJSON, orderedIds, expectedVersions, expectedDurationMs, signal) {
  const ids = orderedIds.slice(0, 6);
  if (!ids.length || signal?.aborted) return null;

  for (const [country, lang] of [
    ['cn', 'zh_cn'],
    ['hk', 'zh_cn'],
  ]) {
    if (signal?.aborted) break;
    try {
      const url = `${ITUNES_LOOKUP_ENDPOINT}?${new URLSearchParams({
        id: ids.join(','),
        country,
        lang,
      })}`;
      const root = await requestJSON(url, {
        signal,
        timeoutMs: 2800,
        headers: { Accept: 'application/json' },
      });
      const songs = (root?.results || []).filter((r) => r?.kind === 'song' && r?.trackId);
      if (!songs.length) continue;

      // Prefer the highest-priority matched trackId that preserves version & duration
      const byId = new Map(songs.map((s) => [String(s.trackId), s]));
      let picked = null;
      for (const id of ids) {
        const cand = byId.get(id);
        if (!cand) continue;
        const cMs = Number(cand.trackTimeMillis) || 0;
        if (expectedDurationMs > 10000 && cMs > 10000 && Math.abs(expectedDurationMs - cMs) > 12000) {
          continue;
        }
        if (expectedVersions.size > 0 && !equalSets(expectedVersions, versionTags(cand.trackName))) {
          continue;
        }
        picked = cand;
        break;
      }
      if (!picked) picked = songs[0];

      const locTitle = toSimplifiedChinese(text(picked.trackName));
      const locArtist = toSimplifiedChinese(text(picked.artistName));
      const locAlbum = toSimplifiedChinese(text(picked.collectionName));
      const hasCjk = containsCjk(locTitle) || containsCjk(locArtist);

      if (hasCjk) {
        return {
          title: locTitle,
          artist: locArtist,
          album: locAlbum,
          storefront: country,
          trackId: String(picked.trackId),
        };
      }
      // Track exists on CN storefront but has no CJK metadata -> genuinely Western/non-Chinese track; skip HK call
      if (country === 'cn') {
        return null;
      }
    } catch {
      // try next storefront
    }
  }
  return null;
}

/**
 * Look up Apple Music track IDs & localized Chinese metadata via public iTunes Search + Lookup API.
 * Bridges US/English Windows Apple Music metadata (e.g. "Forget | Zheng Runze",
 * "Unconditional | Eason Chan", "Snow in June | Eason Chan", "紅豆 | Faye Wong")
 * to exact Apple Music IDs AND official Simplified Chinese titles/artists.
 */
const STOREFRONT_LANGS = {
  cn: 'zh_cn',
  hk: 'zh_hk',
  tw: 'zh_tw',
  jp: 'ja_jp',
  kr: 'ko_kr',
  us: 'en_us',
  gb: 'en_gb',
  sg: 'en_sg',
};

export async function lookupItunesTrack(requestJSON, song = {}, signal, preferredStorefront = 'cn') {
  const title = text(song?.title).trim();
  const artist = artistText(song?.artist).trim();
  const album = text(song?.album).trim();
  const expectedDurationMs = durationMs(song);
  if (!hasText(title)) return null;

  const sfCode = STOREFRONT_LANGS[String(preferredStorefront || 'cn').toLowerCase()]
    ? String(preferredStorefront).toLowerCase()
    : 'cn';

  const cacheKey = [sfCode, title, artist, album, String(Math.trunc(expectedDurationMs / 2000))]
    .map(normalize)
    .join('\u0000');
  if (identityCache.has(cacheKey)) return identityCache.get(cacheKey);

  const needsEnglishFirst = !containsCjk(title) || (!!artist && !containsCjk(artist));
  const rawStorefronts = [];
  if (needsEnglishFirst) {
    if (sfCode !== 'cn' && sfCode !== 'us') {
      rawStorefronts.push({ country: sfCode, lang: STOREFRONT_LANGS[sfCode] });
    }
    rawStorefronts.push({ country: 'us', lang: 'en_us' }, { country: 'cn', lang: 'zh_cn' });
  } else {
    rawStorefronts.push({ country: sfCode, lang: STOREFRONT_LANGS[sfCode] });
    if (sfCode !== 'cn') rawStorefronts.push({ country: 'cn', lang: 'zh_cn' });
    if (sfCode !== 'us') rawStorefronts.push({ country: 'us', lang: 'en_us' });
  }
  const seenSf = new Set();
  const storefronts = rawStorefronts.filter((item) => {
    if (seenSf.has(item.country)) return false;
    seenSf.add(item.country);
    return true;
  });

  const scoredIds = new Map();
  let bestMatch = null;
  let bestScore = 0;
  const inputVersions = versionTags(title);

  const runSearch = async (sf, searchTitle, searchArtist) => {
    if (signal?.aborted) return;
    try {
      const query = `${coreTitle(searchTitle) || searchTitle} ${searchArtist}`.trim();
      const url = `${ITUNES_SEARCH_ENDPOINT}?${new URLSearchParams({
        term: query,
        media: 'music',
        entity: 'song',
        limit: '15',
        country: sf.country,
        lang: sf.lang,
      })}`;
      const root = await requestJSON(url, { signal, timeoutMs: 2800, headers: { Accept: 'application/json' } });
      if (!Array.isArray(root?.results)) return;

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

        const tSim = textSimilarity(coreTitle(searchTitle) || searchTitle, coreTitle(cTitle) || cTitle);
        const aSim = searchArtist ? textSimilarity(searchArtist, cArtist) : 0.7;
        const albSim = album && cAlbum ? textSimilarity(album, cAlbum) : 0;
        const durBonus = expectedDurationMs > 0 && cMs > 0 ? durationScore(expectedDurationMs, cMs) : 0;

        if (tSim < 0.65) return;
        if (
          searchArtist &&
          aSim < 0.45 &&
          !artistsCompatible(normalize(searchArtist), normalize(cArtist), searchArtist, cArtist)
        ) {
          return;
        }

        const score = tSim * 50 + aSim * 25 + albSim * 15 + durBonus + Math.max(0, 8 - idx);
        if (score >= 58) {
          const id = String(cand.trackId);
          if (!scoredIds.has(id) || score > scoredIds.get(id)) {
            scoredIds.set(id, score);
          }
          if (score > bestScore) {
            bestScore = score;
            bestMatch = {
              appleMusicId: id,
              title: cTitle,
              artist: cArtist,
              album: cAlbum,
              storefront: sf.country,
              duration: cMs > 0 ? cMs / 1000 : song.duration || 0,
            };
          }
        }
      });
    } catch {
      // ignore storefront failure
    }
  };

  for (const sf of storefronts) {
    if (signal?.aborted) break;
    await runSearch(sf, title, artist);
    if (bestScore >= 82) break;
  }

  // Fallback for mixed CJK title + English/romanized artist (e.g. "瞬 | Zheng Runze")
  let localized = null;
  if (scoredIds.size === 0 && artist && !containsCjk(artist) && !signal?.aborted) {
    const cnArtist = await resolveChineseArtistName(requestJSON, artist, signal);
    if (cnArtist) {
      await runSearch({ country: 'cn', lang: 'zh_cn' }, toSimplifiedChinese(title), cnArtist);
      if (bestMatch) {
        localized = {
          title: toSimplifiedChinese(bestMatch.title),
          artist: toSimplifiedChinese(bestMatch.artist),
          album: toSimplifiedChinese(bestMatch.album),
        };
      } else {
        localized = {
          title: toSimplifiedChinese(title),
          artist: cnArtist,
          album: toSimplifiedChinese(album),
        };
      }
    }
  }

  const orderedIds = [...scoredIds.entries()]
    .sort((a, b) => b[1] - a[1])
    .map(([id]) => id);

  // Cross-storefront CN/HK Track-ID localization when matched track is English/non-CJK or non-CN
  const bestNeedsCnLookup =
    orderedIds.length > 0 &&
    !localized &&
    (!bestMatch ||
      bestMatch.storefront !== 'cn' ||
      !containsCjk(bestMatch.title) ||
      (!!artist && !containsCjk(bestMatch.artist)));

  if (bestNeedsCnLookup && !signal?.aborted) {
    const cnHit = await localizeTrackIdsToChinese(
      requestJSON,
      orderedIds,
      inputVersions,
      expectedDurationMs,
      signal
    );
    if (cnHit) {
      localized = {
        title: cnHit.title,
        artist: cnHit.artist,
        album: cnHit.album,
      };
    }
  }

  let result = bestMatch
    ? { ...bestMatch, appleMusicIds: orderedIds }
    : orderedIds.length > 0
      ? { appleMusicId: orderedIds[0], appleMusicIds: orderedIds }
      : null;

  if (localized && (localized.title || localized.artist)) {
    result = {
      ...(result || { appleMusicIds: [] }),
      localizedTitle: localized.title || undefined,
      localizedArtist: localized.artist || undefined,
      localizedAlbum: localized.album || undefined,
    };
  }

  if (identityCache.size >= IDENTITY_CACHE_LIMIT) {
    identityCache.delete(identityCache.keys().next().value);
  }
  identityCache.set(cacheKey, result);
  return result;
}
