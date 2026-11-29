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
  durationSec?: number;
  lastUpdatedUtcMs?: number;
  serverTimeMs?: number;
  coverChanged?: boolean;
  coverDataUrl?: string | null;
}

export interface AutoLyricsResponse {
  found: boolean;
  fromCache?: boolean;
  source?: string;
  format?: 'ttml' | 'yrc' | 'lrc';
  syllableSynced?: boolean;
  content?: string;
  translationLrc?: string;
  matchedTitle?: string;
  matchedArtist?: string;
  reason?: string;
}

export interface LiveSyncStatus {
  enabled: boolean;
  bridgeOnline: boolean;
  hasSession: boolean;
  isAppleMusic: boolean;
  appLabel: string;
  lyricStatus: 'idle' | 'loading' | 'matched' | 'not_found';
  lyricSource: string;
  syllableSynced: boolean;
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
  action: 'toggle' | 'next' | 'prev' | 'seek',
  positionSec?: number
): Promise<boolean> {
  try {
    const res = await fetch('/api/smtc/control', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ action, positionSec }),
    });
    const json = (await res.json()) as { ok?: boolean };
    return Boolean(json.ok);
  } catch {
    return false;
  }
}

export async function fetchAutoLyrics(params: {
  title: string;
  artist: string;
  album?: string;
  durationSec?: number;
  force?: boolean;
}): Promise<AutoLyricsResponse> {
  const qs = new URLSearchParams({
    title: params.title,
    artist: params.artist,
    album: params.album || '',
    duration: String(Math.round(params.durationSec || 0)),
    force: params.force ? '1' : '0',
  });
  try {
    const res = await fetch(`/api/lyrics?${qs.toString()}`);
    if (!res.ok) return { found: false, reason: 'HTTP_ERROR' };
    return (await res.json()) as AutoLyricsResponse;
  } catch {
    return { found: false, reason: 'NETWORK_ERROR' };
  }
}
