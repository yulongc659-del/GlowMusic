import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const chrome = process.env.CHROME_BIN;
assert.ok(chrome, 'Set CHROME_BIN to an installed Chromium executable and build the offline stage first.');
const stage = await readFile(new URL('../ios-stage/dist/stage-ios.html', import.meta.url), 'utf8');
const folder = await mkdtemp(join(tmpdir(), 'glow-stage-smoke-'));

try {
  const harness = `
<script>
const stage = window.__AM_STAGE__;
const perf = window.__GLOW_PERF__;
function load(id, word) {
  stage.loadTrack({
    id, title: 'Offline smoke', artist: 'Fixture', durationSec: 40, lyricFormat: 'ttml',
    lyricContent: '<tt><body><div><p begin="1s" end="4s"><span begin="1s" end="4s">' + word +
      '</span></p><p begin="9s" end="11s"><span begin="9s" end="11s">灯</span></p></div></body></tt>',
  });
  stage.syncClock({ positionSec: 2, durationSec: 40, isPlaying: true, trackKey: id,
    timelineSeq: id === 'A' ? 1 : 2, positionCalibrated: true });
}

load('A', 'Aurora');
const disabled = perf.snapshot().length;
perf.enabled = true;
load('B', 'Forever');
setTimeout(() => {
  const counts = {};
  for (const sample of perf.snapshot()) counts[sample.name] = (counts[sample.name] || 0) + 1;
  const gl = document.querySelector('#lyrics').getContext('webgl2');
  const report = document.createElement('pre');
  report.id = 'smoke';
  report.textContent = JSON.stringify({ disabled, counts,
    timerExtension: Boolean(gl?.getExtension('EXT_disjoint_timer_query_webgl2')) });
  document.body.append(report);
}, 3900);
</script>`;
  const file = join(folder, 'stage-smoke.html');
  await writeFile(file, stage.replace('</body>', () => harness + '</body>'));
  const { stdout } = await promisify(execFile)(chrome, [
    '--headless', '--no-first-run', '--disable-background-networking', '--disable-component-update',
    '--disable-sync', '--host-resolver-rules=MAP * ~NOTFOUND',
    '--user-data-dir=' + join(folder, 'profile'),
    '--virtual-time-budget=5000', '--enable-unsafe-swiftshader', '--use-angle=swiftshader',
    '--dump-dom', pathToFileURL(file).href,
  ], { timeout: 45000, maxBuffer: 4 * 1024 * 1024 });
  const serialized = /<pre id="smoke">([^<]+)<\/pre>/.exec(stdout)?.[1];
  assert.ok(serialized, 'The offline document did not report its stage samples.');
  const report = JSON.parse(serialized);
  assert.equal(report.disabled, 0);
  for (const metric of ['lyrics.parse', 'lyrics.layout', 'atlas.build', 'blur.atlas.submit',
    'blur.backdrop.submit', 'frame.submit', 'frame.cpu', 'memory.webglEstimated']) {
    assert.ok(report.counts[metric] > 0, 'Missing metric ' + metric);
  }
  console.log(JSON.stringify(report, null, 2));
  if (!report.counts['gpu.frame']) {
    console.log('GPU duration unavailable in this headless run. See the device benchmark plan.');
  }
} finally {
  await rm(folder, { force: true, recursive: true });
}
