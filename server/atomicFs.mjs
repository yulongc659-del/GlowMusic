import fs from 'node:fs';
import path from 'node:path';

const RETRYABLE_WIN_CODES = new Set(['EPERM', 'EACCES', 'EBUSY']);

function sleepSync(ms) {
  try {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  } catch {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      // fallback busy wait only if SharedArrayBuffer is unavailable
    }
  }
}

/**
 * Windows-safe atomic JSON/text write:
 * - Writes into a sibling temp file in the same volume
 * - Atomically replaces targetPath via renameSync with short backoff retries for Windows Defender transient locks
 * - Always cleans up the temp file on failure (and does NOT swallow EISDIR/ENOTDIR/etc.)
 */
export function writeFileAtomicSync(targetPath, content, encoding = 'utf8') {
  const resolved = path.resolve(targetPath);
  const dir = path.dirname(resolved);
  fs.mkdirSync(dir, { recursive: true });

  // Fast-fail if targetPath is an existing directory (preserves EISDIR semantics on Windows & POSIX)
  try {
    if (fs.existsSync(resolved) && fs.statSync(resolved).isDirectory()) {
      const err = new Error(`EISDIR: illegal operation on a directory, open '${resolved}'`);
      err.code = 'EISDIR';
      throw err;
    }
  } catch (err) {
    if (err?.code === 'EISDIR') throw err;
  }

  const tmpPath = `${resolved}.${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 7)}.tmp`;
  try {
    fs.writeFileSync(tmpPath, content, encoding);
    const maxAttempts = 5;
    for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
      try {
        fs.renameSync(tmpPath, resolved);
        return;
      } catch (err) {
        if (!RETRYABLE_WIN_CODES.has(err?.code) || attempt === maxAttempts - 1) {
          throw err;
        }
        sleepSync(20 * (attempt + 1));
      }
    }
  } finally {
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch {}
  }
}

/**
 * Archives a corrupt file to `<file>.corrupt.<timestamp>.bak` before an explicit recovery write
 * so the user's raw damaged bytes are never destroyed.
 */
export function backupCorruptFileSync(targetPath) {
  const resolved = path.resolve(targetPath);
  if (!fs.existsSync(resolved)) return null;
  const backupPath = `${resolved}.corrupt.${Date.now()}.bak`;
  try {
    fs.copyFileSync(resolved, backupPath);
    return backupPath;
  } catch {
    return null;
  }
}
