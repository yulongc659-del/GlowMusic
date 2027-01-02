import { toSimplifiedChinese } from './providers/tcrrryMatch.mjs';

/**
 * Pure formatting, normalization, and release classification helpers
 * ported 1:1 from iOS AppleCatalogService.swift (v4.1).
 */

export function normalizeMatchToken(text) {
  return toSimplifiedChinese(String(text || ''))
    .trim()
    .normalize('NFKC')
    .toLowerCase()
    .replace(/[\s\-_·•()[\]（）【】《》'".,!?:;]+/g, '');
}

/**
 * 提取艺人的精确规范化别名集合，用于在严格模式下可靠对齐跨平台名称差异：
 * - 例如「G.E.M. 邓紫棋」-> { "gem邓紫棋", "邓紫棋", "gem" }
 * - 例如「周杰伦 (Jay Chou)」-> { "周杰伦jaychou", "周杰伦", "jaychou" }
 * 仅提取完整分段，绝不做任意子串匹配（避免「周」误命中「周杰伦」）。
 */
export function artistAliasTokens(raw) {
  const simplified = toSimplifiedChinese(String(raw || '')).trim().normalize('NFKC');
  const tokens = new Set();
  const full = normalizeMatchToken(simplified);
  if (!full) return tokens;
  tokens.add(full);

  // 括号内外拆分：如 "周杰伦 (Jay Chou)" -> "周杰伦" + "jaychou"
  const parenRe = /[（(\[【]([^）)\]】]+)[）)\]】]/g;
  let m;
  let hasParen = false;
  while ((m = parenRe.exec(simplified)) !== null) {
    hasParen = true;
    const inner = normalizeMatchToken(m[1]);
    if (inner.length >= 2) tokens.add(inner);
  }
  if (hasParen) {
    const outer = normalizeMatchToken(simplified.replace(parenRe, ' '));
    if (outer.length >= 2) tokens.add(outer);
  }

  // 中英混排拆分：如 "G.E.M. 邓紫棋" -> "邓紫棋" + "gem"
  const cjkOnly = simplified.replace(/[^\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]+/gu, '');
  const latinOnly = simplified
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '');
  if (cjkOnly && latinOnly) {
    if (cjkOnly.length >= 2) tokens.add(cjkOnly);
    if (latinOnly.length >= 3) tokens.add(latinOnly);
  }

  return tokens;
}

export function isReliableArtistNameMatch(queryName, candidateName) {
  const qTokens = artistAliasTokens(queryName);
  const cTokens = artistAliasTokens(candidateName);
  if (qTokens.size === 0 || cTokens.size === 0) return false;
  for (const qt of qTokens) {
    if (cTokens.has(qt)) return true;
  }
  return false;
}

const APPLE_STOREFRONT_FALLBACK_ORDER = ['hk', 'tw', 'cn', 'us', 'jp', 'kr', 'sg'];

export function fallbackAppleStorefronts(primary = 'cn') {
  const cleanPrimary = String(primary || 'cn').trim().toLowerCase() || 'cn';
  const order = [cleanPrimary];
  for (const sf of APPLE_STOREFRONT_FALLBACK_ORDER) {
    if (!order.includes(sf)) order.push(sf);
  }
  return order;
}

/**
 * 在 iTunes `musicArtist` 搜索结果中挑选最可信的官方艺人（1:1 对齐 iOS v4.1）：
 * 先统一繁简体与符号再比对，并优先具备主音乐流派 (`primaryGenreName`) 的高热度条目，
 * 避免简体查询「周杰伦」时跳过首位官方繁体「周杰倫」而误命中缺流派的山寨同名账号。
 */
export function selectBestItunesArtistCandidate(rows, query, { allowUnrelatedFallback = true } = {}) {
  if (!Array.isArray(rows) || rows.length === 0) return null;
  const normQuery = normalizeMatchToken(query);
  if (!normQuery) return allowUnrelatedFallback ? rows[0] : null;

  const hasGenre = (row) => String(row?.primaryGenreName || '').trim().length > 0;

  const exactWithGenre = rows.find(
    (row) => normalizeMatchToken(row?.artistName) === normQuery && hasGenre(row)
  );
  if (exactWithGenre) return exactWithGenre;

  const exactAny = rows.find((row) => normalizeMatchToken(row?.artistName) === normQuery);
  if (exactAny) return exactAny;

  const fuzzyWithGenre = rows.find((row) => {
    const cand = normalizeMatchToken(row?.artistName);
    return cand && (cand.includes(normQuery) || normQuery.includes(cand)) && hasGenre(row);
  });
  if (fuzzyWithGenre) return fuzzyWithGenre;

  const fuzzyAny = rows.find((row) => {
    const cand = normalizeMatchToken(row?.artistName);
    return cand && (cand.includes(normQuery) || normQuery.includes(cand));
  });
  if (fuzzyAny) return fuzzyAny;

  return allowUnrelatedFallback ? rows[0] : null;
}

export function cleanEditorialText(raw) {
  return String(raw || '')
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<[^>]+>/g, '')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, ' ')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

export function formatChineseDate(isoPrefix) {
  const datePart = String(isoPrefix || '').trim().slice(0, 10);
  const m = datePart.match(/^(\d{4})-(\d{1,2})-(\d{1,2})$/);
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (y < 1900 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  return `${y}年${mo}月${d}日`;
}

export function formatChineseDateFromMillis(millis) {
  const num = Number(millis || 0);
  if (!Number.isFinite(num) || num === 0) return { date: null, year: null };
  const ms = Math.abs(num) > 10_000_000_000 ? num : num * 1000;
  // Convert in UTC+8 to match Chinese release dates (same as iOS Calendar UTC+8)
  const dt = new Date(ms + 8 * 3600 * 1000);
  const y = dt.getUTCFullYear();
  const m = dt.getUTCMonth() + 1;
  const d = dt.getUTCDate();
  if (!Number.isFinite(y) || y < 1900) return { date: null, year: null };
  return { date: `${y}年${m}月${d}日`, year: String(y) };
}

export function releaseOrder(card) {
  const parts = String(card?.releaseDate || '')
    .split(/\D+/)
    .filter(Boolean)
    .slice(0, 3)
    .map((x) => Number(x));
  const year = parts[0] || Number(card?.releaseYear || 0) || 0;
  if (year < 1 || year > 9999) return 0;
  const month = parts[1] >= 1 && parts[1] <= 12 ? parts[1] : 0;
  const day = parts[2] >= 1 && parts[2] <= 31 ? parts[2] : 0;
  return year * 10000 + month * 100 + day;
}

/**
 * Classifies an artist's releases into latestRelease, essentialAlbums, albums, and singlesAndEPs.
 */
export function classifyArtistReleases(all) {
  const seen = new Set();
  const sorted = (Array.isArray(all) ? all : [])
    .map((card) => ({ card, ord: releaseOrder(card) }))
    .sort((a, b) => b.ord - a.ord)
    .map((x) => x.card)
    .filter((card) => {
      const key = `${String(card?.title || '').toLowerCase()}|${card?.releaseYear || ''}`;
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    });

  const albums = [];
  const singlesAndEPs = [];
  for (const card of sorted) {
    const lower = String(card?.title || '').toLowerCase();
    const count = Number(card?.trackCount || 0);
    const desc = String(card?.description || card?.badge || '').toLowerCase();
    const isSingleOrEP =
      lower.includes(' - single') ||
      lower.includes(' - ep') ||
      desc.includes('single') ||
      desc.includes('单曲') ||
      (count > 0 && count <= 5);
    if (isSingleOrEP) {
      singlesAndEPs.push(card);
    } else {
      albums.push(card);
    }
  }

  const latestRelease = sorted[0] || null;
  let essentialAlbums;
  if (albums.length >= 4) {
    const studio = albums.filter((a) => Number(a?.trackCount ?? 8) >= 7);
    essentialAlbums = (studio.length >= 3 ? studio : albums).slice(0, 3);
  } else {
    essentialAlbums = albums.slice(0, 3);
  }

  return { latestRelease, essentialAlbums, albums, singlesAndEPs };
}
