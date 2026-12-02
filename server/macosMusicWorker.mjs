import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const ARTWORK_TMP_PATH = path.join(os.tmpdir(), 'am-lyric-macos-artwork.bin');

const POLL_STATE_APPLESCRIPT = `
set rs to character id 30
if application "Music" is not running then
  return "NOT_RUNNING"
end if
tell application "Music"
  set ps to (player state as string)
  if ps is "stopped" then
    return "STOPPED"
  end if
  try
    set tName to (name of current track as string)
    set tArtist to (artist of current track as string)
    set tAlbum to (album of current track as string)
    set tDur to (duration of current track as string)
    set tId to (persistent ID of current track as string)
  on error
    return "NO_TRACK"
  end try
  set pPos to 0
  try
    set pPos to (player position as string)
  end try
  set sVol to 100
  try
    set sVol to (sound volume as string)
  end try
  set sMute to "false"
  try
    set sMute to (mute as string)
  end try
  set sShuf to "false"
  try
    set sShuf to (shuffle enabled as string)
  end try
  set sRep to "off"
  try
    set sRep to (song repeat as string)
  end try
  return "OK" & rs & ps & rs & tId & rs & tName & rs & tArtist & rs & tAlbum & rs & pPos & rs & tDur & rs & sVol & rs & sMute & rs & sShuf & rs & sRep
end tell
`;

const EXPORT_ARTWORK_APPLESCRIPT = `
on run argv
  set outPath to item 1 of argv
  if application "Music" is not running then
    return "NO"
  end if
  tell application "Music"
    try
      if (count of artworks of current track) is 0 then
        return "NO"
      end if
      set artData to raw data of artwork 1 of current track
      set fRef to open for access (POSIX file outPath) with write permission
      set eof fRef to 0
      write artData to fRef
      close access fRef
      return "OK"
    on error
      try
        close access (POSIX file outPath)
      end try
      return "NO"
    end try
  end tell
end run
`;

function runOsaScript(script, args = [], timeoutMs = 3500) {
  return new Promise((resolve, reject) => {
    const argv = ['-e', script];
    if (args.length > 0) {
      argv.push('--', ...args);
    }
    execFile(
      'osascript',
      argv,
      { timeout: timeoutMs, maxBuffer: 512 * 1024 },
      (err, stdout, stderr) => {
        if (err) {
          reject(new Error((stderr || err.message || 'osascript failed').trim()));
        } else {
          resolve(String(stdout || '').trim());
        }
      }
    );
  });
}

function detectImageMime(buf) {
  if (!buf || buf.length < 4) return 'image/jpeg';
  if (buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) return 'image/png';
  if (buf[0] === 0x47 && buf[1] === 0x49 && buf[2] === 0x46) return 'image/gif';
  if (buf[0] === 0x52 && buf[1] === 0x49 && buf[2] === 0x46 && buf[3] === 0x46) return 'image/webp';
  return 'image/jpeg';
}

async function fetchArtworkDataUrl(title, artist) {
  try {
    const res = await runOsaScript(EXPORT_ARTWORK_APPLESCRIPT, [ARTWORK_TMP_PATH], 2500);
    if (res === 'OK' && fs.existsSync(ARTWORK_TMP_PATH)) {
      const buf = fs.readFileSync(ARTWORK_TMP_PATH);
      if (buf.length > 128 && buf.length < 4 * 1024 * 1024) {
        const mime = detectImageMime(buf);
        return `data:${mime};base64,${buf.toString('base64')}`;
      }
    }
  } catch {
    // fallback below
  }

  // Fallback for Apple Music cloud streaming tracks where Music.app AppleScript exposes 0 local artworks
  const q = `${title || ''} ${artist || ''}`.trim();
  if (!q) return null;
  try {
    const params = new URLSearchParams({
      term: q,
      media: 'music',
      entity: 'song',
      limit: '3',
      country: 'us',
    });
    const resp = await fetch(`https://itunes.apple.com/search?${params.toString()}`, {
      signal: AbortSignal.timeout(4000),
    });
    if (!resp.ok) return null;
    const data = await resp.json();
    const artUrl = String(data?.results?.[0]?.artworkUrl100 || '').replace(/100x100bb/i, '500x500bb');
    if (!artUrl) return null;
    const imgResp = await fetch(artUrl, { signal: AbortSignal.timeout(4500) });
    if (!imgResp.ok) return null;
    const buf = Buffer.from(await imgResp.arrayBuffer());
    if (buf.length < 128) return null;
    const mime = imgResp.headers.get('content-type') || detectImageMime(buf);
    return `data:${mime};base64,${buf.toString('base64')}`;
  } catch {
    return null;
  }
}

function normalizeMacRepeat(raw) {
  const s = String(raw || '').trim().toLowerCase();
  if (s === 'one') return 'one';
  if (s === 'all') return 'all';
  return 'off';
}

function parseLocaleFloat(raw) {
  const cleaned = String(raw || '0').trim().replace(',', '.');
  const num = Number.parseFloat(cleaned);
  return Number.isFinite(num) ? num : 0;
}

/**
 * Native macOS Music.app Live Sync & Control Worker.
 * Emits the exact same SmtcSnapshot JSON shape as Windows smtc-worker.ps1.
 */
export function createMacOsMusicWorker({ onSnapshot, onError }) {
  let stopped = false;
  let timer = null;
  let polling = false;
  let timelineSeq = 0;
  let lastTrackKey = '';
  let lastCoverDataUrl = null;
  let lastEmitted = null;
  let lastEmitAtMs = 0;
  let lastExpectedPosSec = 0;
  let lastPollMs = 0;

  const scheduleNext = (delayMs) => {
    if (stopped) return;
    if (timer) clearTimeout(timer);
    timer = setTimeout(pollOnce, delayMs);
  };

  const pollOnce = async () => {
    if (stopped || polling) return;
    polling = true;
    const nowMs = Date.now();
    try {
      const raw = await runOsaScript(POLL_STATE_APPLESCRIPT, [], 2500);

      if (!raw || raw === 'NOT_RUNNING' || raw === 'STOPPED' || raw === 'NO_TRACK') {
        const wasActive = Boolean(lastEmitted?.hasSession);
        if (wasActive || !lastEmitted) {
          lastTrackKey = '';
          lastCoverDataUrl = null;
          const emptySnap = {
            connected: true,
            hasSession: false,
            appId: 'com.apple.Music',
            isAppleMusic: true,
            status: 'Stopped',
            isPlaying: false,
            serverTimeMs: nowMs,
          };
          lastEmitted = emptySnap;
          lastEmitAtMs = nowMs;
          onSnapshot(emptySnap);
        }
        scheduleNext(1000);
        return;
      }

      const parts = raw.split('\x1e');
      if (parts[0] !== 'OK' || parts.length < 12) {
        scheduleNext(800);
        return;
      }

      const [, playerState, persistentId, title, artist, album, posStr, durStr, volStr, muteStr, shufStr, repStr] = parts;
      const isPlaying = playerState.toLowerCase() === 'playing';
      const status = isPlaying ? 'Playing' : 'Paused';
      const positionSec = Math.max(0, parseLocaleFloat(posStr));
      const durationSec = Math.max(0, parseLocaleFloat(durStr));
      const volPct = Math.max(0, Math.min(100, Math.round(parseLocaleFloat(volStr))));
      const volume = Number((volPct / 100).toFixed(3));
      const muted = String(muteStr).toLowerCase() === 'true';
      const shuffleActive = String(shufStr).toLowerCase() === 'true';
      const repeatMode = normalizeMacRepeat(repStr);
      const trackKey = `${persistentId || ''}|${title}|${artist}|${Math.round(durationSec)}`;

      let coverChanged = false;
      if (trackKey !== lastTrackKey) {
        lastTrackKey = trackKey;
        lastCoverDataUrl = await fetchArtworkDataUrl(title, artist);
        coverChanged = true;
      }

      const dtSec = lastPollMs > 0 ? (nowMs - lastPollMs) * 0.001 : 0;
      const expectedPos = lastEmitted?.isPlaying ? lastExpectedPosSec + dtSec : lastExpectedPosSec;
      const jumped = lastEmitted && Math.abs(positionSec - expectedPos) > 0.35;

      const stateChanged =
        coverChanged ||
        !lastEmitted ||
        !lastEmitted.hasSession ||
        lastEmitted.isPlaying !== isPlaying ||
        lastEmitted.volume !== volume ||
        lastEmitted.muted !== muted ||
        lastEmitted.shuffleActive !== shuffleActive ||
        lastEmitted.repeatMode !== repeatMode ||
        jumped ||
        nowMs - lastEmitAtMs >= 1500;

      lastExpectedPosSec = positionSec;
      lastPollMs = nowMs;

      if (stateChanged) {
        timelineSeq += 1;
        const snap = {
          connected: true,
          hasSession: true,
          appId: 'com.apple.Music',
          isAppleMusic: true,
          status,
          isPlaying,
          title,
          artist,
          album,
          trackKey,
          positionSec: Number(positionSec.toFixed(4)),
          rawPositionSec: Number(positionSec.toFixed(4)),
          startSec: 0,
          durationSec: Number(durationSec.toFixed(3)),
          lastUpdatedUtcMs: nowMs,
          serverTimeMs: nowMs,
          timelineSeq,
          positionCalibrated: true,
          isWholeSecond: false,
          volume,
          muted,
          shuffleActive,
          repeatMode,
          canSmtcSeek: true,
          coverChanged,
          ...(coverChanged ? { coverDataUrl: lastCoverDataUrl } : {}),
        };
        lastEmitted = { ...snap, coverDataUrl: lastCoverDataUrl };
        lastEmitAtMs = nowMs;
        onSnapshot(snap);
      }

      scheduleNext(isPlaying ? 350 : 900);
    } catch (err) {
      if (onError) onError(err?.message || String(err));
      scheduleNext(1800);
    } finally {
      polling = false;
    }
  };

  const sendControl = async (payload = {}) => {
    const action = String(payload.action || '').trim();
    if (!action) return { ok: false, method: 'none', reason: 'MISSING_ACTION' };

    try {
      let script = '';
      if (action === 'toggle') {
        script = 'tell application "Music" to playpause';
      } else if (action === 'play') {
        script = 'tell application "Music" to play';
      } else if (action === 'pause') {
        script = 'tell application "Music" to pause';
      } else if (action === 'next') {
        script = 'tell application "Music" to next track';
      } else if (action === 'prev') {
        script = 'tell application "Music" to previous track';
      } else if (action === 'seek') {
        const pos = Number(payload.positionSec);
        if (!Number.isFinite(pos) || pos < 0) {
          return { ok: false, method: 'macos-osa', reason: 'INVALID_POSITION' };
        }
        script = `tell application "Music" to set player position to ${pos.toFixed(3)}`;
      } else if (action === 'volume') {
        const vol = Number(payload.volume);
        if (!Number.isFinite(vol)) {
          return { ok: false, method: 'macos-osa', reason: 'INVALID_VOLUME' };
        }
        const pct = Math.max(0, Math.min(100, Math.round(vol * 100)));
        script = `tell application "Music" to set sound volume to ${pct}`;
      } else if (action === 'mute') {
        const nextMuted = typeof payload.muted === 'boolean' ? payload.muted : !Boolean(lastEmitted?.muted);
        script = `tell application "Music" to set mute to ${nextMuted ? 'true' : 'false'}`;
      } else if (action === 'shuffle') {
        const nextShuffle = typeof payload.shuffle === 'boolean' ? payload.shuffle : !Boolean(lastEmitted?.shuffleActive);
        script = `tell application "Music" to set shuffle enabled to ${nextShuffle ? 'true' : 'false'}`;
      } else if (action === 'repeat') {
        const mode = normalizeMacRepeat(payload.repeatMode);
        script = `tell application "Music" to set song repeat to ${mode}`;
      } else if (action === 'favorite') {
        script = `
tell application "Music"
  try
    set favorited of current track to true
  on error
    set loved of current track to true
  end try
end tell`;
      } else if (action === 'play_track') {
        // After macOS `open music://...`, wait briefly and trigger play if Music.app navigated but remained paused
        script = `
tell application "Music"
  activate
  delay 0.8
  if (player state as string) is not "playing" then
    try
      play
    end try
  end if
  return (player state as string)
end tell`;
      } else {
        return { ok: false, method: 'macos-osa', reason: `UNSUPPORTED_ACTION_${action}` };
      }

      const out = await runOsaScript(script, [], action === 'play_track' ? 5000 : 3000);
      // Immediately trigger a fresh poll so SSE updates without waiting for next tick
      setTimeout(() => void pollOnce(), 120);

      if (action === 'play_track') {
        const playingNow = String(out || '').toLowerCase() === 'playing';
        return {
          ok: playingNow,
          method: 'macos-osa',
          reason: playingNow ? '' : 'OPENED_ONLY',
          detail: out,
        };
      }

      return {
        ok: true,
        method: 'macos-osa',
        volume: action === 'volume' ? Number(payload.volume) : lastEmitted?.volume ?? null,
        muted: action === 'mute' ? Boolean(payload.muted) : Boolean(lastEmitted?.muted),
      };
    } catch (err) {
      return {
        ok: false,
        method: 'macos-osa',
        reason: 'OSASCRIPT_ERROR',
        detail: err?.message || String(err),
      };
    }
  };

  // Kick off initial poll
  void pollOnce();

  return {
    sendControl,
    stop() {
      stopped = true;
      if (timer) clearTimeout(timer);
      timer = null;
    },
  };
}
