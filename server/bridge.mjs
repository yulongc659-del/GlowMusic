import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { normalizeTrackQuery, resolveAutoLyrics } from './lyricsFetcher.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WORKER_SCRIPT = path.join(__dirname, 'smtc-worker.ps1');
const CMD_FILE = path.join(__dirname, '.smtc-cmd.txt');
const PORT = Number(process.env.BRIDGE_PORT || 5174);

let workerProc = null;
let latestState = {
  connected: false,
  hasSession: false,
  serverTimeMs: Date.now(),
};
let latestCoverDataUrl = null;
let lastTrackKey = '';

const sseClients = new Set();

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

function startSmtcWorker() {
  if (workerProc) return;

  console.log('[bridge] Spawning Windows WinRT SMTC worker...');
  const proc = spawn(
    'powershell.exe',
    ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', WORKER_SCRIPT, '-CmdFile', CMD_FILE],
    {
      stdio: ['ignore', 'pipe', 'pipe'],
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
        if (msg.error) {
          console.error('[smtc-worker] Error:', msg.error);
          continue;
        }

        if (msg.hasSession) {
          const norm = normalizeTrackQuery(msg.title, msg.artist, msg.album);
          msg.cleanTitle = norm.title;
          msg.cleanArtist = norm.artist;
          msg.cleanAlbum = norm.album;

          if (msg.coverChanged || msg.trackKey !== lastTrackKey) {
            lastTrackKey = msg.trackKey;
            latestCoverDataUrl = msg.coverDataUrl || null;
          }
          // Keep coverUrl cached in latestState for new SSE clients, but omit duplicate base64 on heartbeats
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
    console.warn(`[bridge] SMTC worker exited (code=${code}), restarting in 2s...`);
    workerProc = null;
    setTimeout(startSmtcWorker, 2000);
  });
}

function sendControl(action, positionSec) {
  if (!workerProc) return false;
  let cmd = '';
  if (action === 'toggle') cmd = 'TOGGLE_PLAY';
  else if (action === 'next') cmd = 'NEXT';
  else if (action === 'prev') cmd = 'PREV';
  else if (action === 'seek' && typeof positionSec === 'number') {
    cmd = `SEEK:${Math.max(0, positionSec).toFixed(3)}`;
  }
  if (!cmd) return false;
  try {
    fs.appendFileSync(CMD_FILE, `${cmd}\n`, 'utf8');
    return true;
  } catch {
    return false;
  }
}

function readJsonBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => {
      data += c;
      if (data.length > 65536) req.destroy();
    });
    req.on('end', () => {
      try {
        resolve(JSON.parse(data || '{}'));
      } catch {
        resolve({});
      }
    });
  });
}

const server = http.createServer(async (req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');

  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    res.end();
    return;
  }

  const url = new URL(req.url || '/', `http://127.0.0.1:${PORT}`);

  if (url.pathname === '/api/health') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(
      JSON.stringify({
        ok: true,
        smtcRunning: Boolean(workerProc),
        hasSession: Boolean(latestState.hasSession),
        isAppleMusic: Boolean(latestState.isAppleMusic),
      })
    );
    return;
  }

  if (url.pathname === '/api/smtc/state') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(latestState));
    return;
  }

  if (url.pathname === '/api/smtc/stream') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
    });
    res.write(`data: ${JSON.stringify(latestState)}\n\n`);
    sseClients.add(res);
    req.on('close', () => {
      sseClients.delete(res);
    });
    return;
  }

  if (url.pathname === '/api/smtc/control' && req.method === 'POST') {
    const body = await readJsonBody(req);
    const ok = sendControl(body.action, body.positionSec);
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({ ok }));
    return;
  }

  if (url.pathname === '/api/lyrics') {
    const title = url.searchParams.get('title') || '';
    const artist = url.searchParams.get('artist') || '';
    const album = url.searchParams.get('album') || '';
    const durationSec = parseFloat(url.searchParams.get('duration') || '0') || 0;
    const force = url.searchParams.get('force') === '1';

    const result = await resolveAutoLyrics({ title, artist, album, durationSec, force });
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(result));
    return;
  }

  res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify({ error: 'Not found' }));
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`[bridge] Live SMTC & Multi-Source Lyrics Bridge listening on http://127.0.0.1:${PORT}`);
  startSmtcWorker();
});

process.on('SIGINT', () => {
  if (workerProc) workerProc.kill();
  process.exit(0);
});
process.on('SIGTERM', () => {
  if (workerProc) workerProc.kill();
  process.exit(0);
});
