export type LyricSourcePref = 'auto' | 'ttml' | 'qq' | 'kugou' | 'netease' | 'soda' | 'lrclib';

export const LYRIC_SOURCE_OPTIONS: { id: LyricSourcePref; label: string; shortLabel: string }[] = [
  { id: 'auto', label: '自动最优', shortLabel: '自动' },
  { id: 'ttml', label: 'TTML 精校逐字', shortLabel: 'TTML' },
  { id: 'qq', label: 'QQ 音乐 QRC', shortLabel: 'QQ' },
  { id: 'kugou', label: '酷狗 KRC', shortLabel: '酷狗' },
  { id: 'netease', label: '网易云 YRC', shortLabel: '网易云' },
  { id: 'soda', label: '汽水音乐', shortLabel: '汽水' },
  { id: 'lrclib', label: 'LRCLIB', shortLabel: 'LRC' },
];

export type RepeatMode = 'off' | 'all' | 'one';

export interface SmtcSnapshot {
  connected: boolean;
  hasSession: boolean;
  appId?: string;
  isAppleMusic?: boolean;
  status?: string;
  isPlaying?: boolean;
  title?: string;
  artist?: string;
  album?: string;
  cleanTitle?: string;
  cleanArtist?: string;
  cleanAlbum?: string;
  trackKey?: string;
  positionSec?: number;
  rawPositionSec?: number;
  startSec?: number;
  durationSec?: number;
  lastUpdatedUtcMs?: number;
  serverTimeMs?: number;
  timelineSeq?: number;
  positionCalibrated?: boolean;
  isWholeSecond?: boolean;
  volume?: number | null;
  muted?: boolean;
  browserAudioFound?: boolean;
  browserVolume?: number | null;
  browserMuted?: boolean;
  shuffleActive?: boolean | null;
  repeatMode?: RepeatMode;
  canSmtcSeek?: boolean;
  coverChanged?: boolean;
  coverDataUrl?: string | null;
}

export type SmtcControlAction =
  | 'toggle'
  | 'play'
  | 'pause'
  | 'next'
  | 'prev'
  | 'seek'
  | 'volume'
  | 'mute'
  | 'browser_volume'
  | 'browser_mute'
  | 'shuffle'
  | 'repeat'
  | 'favorite';

export interface SmtcControlPayload {
  action: SmtcControlAction;
  positionSec?: number;
  volume?: number;
  muted?: boolean;
  shuffle?: boolean;
  repeatMode?: RepeatMode;
}

export interface SmtcControlResult {
  ok: boolean;
  method?: string;
  reason?: string;
  volume?: number | null;
  muted?: boolean;
}

export interface AutoLyricsResponse {
  found: boolean;
  fromCache?: boolean;
  source?: string;
  sourceId?: string;
  sourcePref?: LyricSourcePref;
  format?: 'ttml' | 'yrc' | 'lrc';
  syllableSynced?: boolean;
  translationBackfilled?: boolean;
  instrumental?: boolean;
  content?: string;
  translationLrc?: string;
  matchedTitle?: string;
  matchedArtist?: string;
  reason?: string;
  retryAfterSec?: number;
}

export function inferMatchedLyricSource(
  sourceId?: string | null,
  sourceLabel?: string | null
): LyricSourcePref | null {
  const id = String(sourceId || '').trim().toLowerCase();
  if (id === 'ttml' || id === 'amll' || id === 'lunabeat') return 'ttml';
  if (id === 'qq' || id === 'qrc') return 'qq';
  if (id === 'kugou' || id === 'krc') return 'kugou';
  if (id === 'netease' || id === 'yrc') return 'netease';
  if (id === 'soda' || id === 'qishui') return 'soda';
  if (id === 'lrclib') return 'lrclib';

  const label = String(sourceLabel || '').trim().toLowerCase();
  if (!label) return null;
  if (label.includes('ttml') || label.includes('amll') || label.includes('lunabeat')) return 'ttml';
  if (label.includes('qq') || label.includes('qrc')) return 'qq';
  if (label.includes('酷狗') || label.includes('kugou') || label.includes('krc')) return 'kugou';
  if (label.includes('网易') || label.includes('netease') || label.includes('yrc')) return 'netease';
  if (label.includes('汽水') || label.includes('soda') || label.includes('qishui')) return 'soda';
  if (label.includes('lrclib')) return 'lrclib';
  return null;
}

export interface LiveSyncStatus {
  enabled: boolean;
  bridgeOnline: boolean;
  hasSession: boolean;
  isAppleMusic: boolean;
  appLabel: string;
  lyricStatus: 'idle' | 'loading' | 'matched' | 'not_found' | 'instrumental' | 'rate_limited' | 'error';
  lyricSource: string;
  lyricSourcePref: LyricSourcePref;
  /** 当前曲目实际命中的具体词源（自动匹配成功后更新，供播放页菜单自动勾选，1:1 iOS v4.1） */
  matchedLyricSource?: LyricSourcePref | null;
  syllableSynced: boolean;
  translationBackfilled?: boolean;
  lyricOffsetSec: number;
}

export function formatAppLabel(appId?: string, isAppleMusic?: boolean): string {
  if (isAppleMusic) return 'Apple Music';
  if (!appId) return '等待媒体播放';
  const clean = appId.split('!')[0].split('.').pop() || appId;
  return clean.replace(/\.exe$/i, '');
}

export function subscribeSmtc(
  onSnapshot: (snap: SmtcSnapshot) => void,
  onConnectionChange: (online: boolean) => void
): () => void {
  if (typeof EventSource === 'undefined') {
    onConnectionChange(false);
    return () => {};
  }
  let closed = false;
  let es: EventSource | null = null;
  let retryTimer: number | null = null;

  const connect = () => {
    if (closed) return;
    es = new EventSource('/api/smtc/stream');
    es.onopen = () => {
      onConnectionChange(true);
    };
    es.onmessage = (ev) => {
      try {
        const data = JSON.parse(ev.data) as SmtcSnapshot;
        onConnectionChange(true);
        onSnapshot(data);
      } catch {
        // ignore malformed chunk
      }
    };
    es.onerror = () => {
      onConnectionChange(false);
      es?.close();
      es = null;
      if (!closed) {
        retryTimer = window.setTimeout(connect, 2000);
      }
    };
  };

  connect();

  return () => {
    closed = true;
    if (retryTimer !== null) window.clearTimeout(retryTimer);
    es?.close();
  };
}

export async function sendSmtcControl(
  actionOrPayload: SmtcControlAction | SmtcControlPayload,
  positionSec?: number
): Promise<SmtcControlResult> {
  const payload: SmtcControlPayload =
    typeof actionOrPayload === 'string'
      ? { action: actionOrPayload, positionSec }
      : actionOrPayload;
  try {
    const res = await fetch('/api/smtc/control', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    const json = (await res.json()) as SmtcControlResult;
    return {
      ok: Boolean(json.ok),
      method: json.method || 'none',
      reason: json.reason || '',
      volume: json.volume ?? null,
      muted: Boolean(json.muted),
    };
  } catch {
    return { ok: false, method: 'none', reason: 'NETWORK_ERROR' };
  }
}

export async function fetchAutoLyrics(params: {
  title: string;
  artist: string;
  album?: string;
  durationSec?: number;
  force?: boolean;
  sourcePref?: LyricSourcePref;
  storefront?: string;
  trackId?: string;
  qqSongId?: string;
  autoBackfillTranslation?: boolean;
}): Promise<AutoLyricsResponse> {
  const qs = new URLSearchParams({
    title: params.title,
    artist: params.artist,
    album: params.album || '',
    duration: String(Math.round(params.durationSec || 0)),
    force: params.force ? '1' : '0',
  });
  if (params.sourcePref) qs.set('source', params.sourcePref);
  if (params.storefront) qs.set('storefront', params.storefront);
  if (params.trackId) qs.set('trackId', params.trackId);
  if (params.qqSongId) qs.set('qqSongId', params.qqSongId);
  if (typeof params.autoBackfillTranslation === 'boolean') {
    qs.set('backfill', params.autoBackfillTranslation ? '1' : '0');
  }
  try {
    const res = await fetch(`/api/lyrics?${qs.toString()}`);
    if (res.status === 429) {
      const ra = Number(res.headers.get('retry-after') || 0);
      return {
        found: false,
        reason: 'RATE_LIMITED',
        ...(Number.isFinite(ra) && ra > 0 ? { retryAfterSec: Math.round(ra) } : {}),
      };
    }
    if (!res.ok) {
      return { found: false, reason: 'TEMPORARILY_UNAVAILABLE' };
    }
    return (await res.json()) as AutoLyricsResponse;
  } catch {
    return { found: false, reason: 'TEMPORARILY_UNAVAILABLE' };
  }
}
