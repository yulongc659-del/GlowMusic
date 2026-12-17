import { copyFile, mkdtemp, rm } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const nativeRequire = createRequire(import.meta.url);
const stores = {
  library: ['libraryStore.mjs', '.library-state.json'],
  settings: ['settingsStore.mjs', '.app-settings.json'],
};

// These modules resolve their paths relative to import.meta.url. Unique copies
// isolate both persistence and module state, including when testing a restart.
export async function withStore(kind, run) {
  const [moduleName, fileName] = stores[kind];
  const folder = await mkdtemp(join(tmpdir(), 'glow-store-test-'));
  const source = new URL('../../server/' + moduleName, import.meta.url);
  let instance = 0;
  const load = async () => {
    const modulePath = join(folder, (++instance) + '-' + moduleName);
    await copyFile(source, modulePath);
    return nativeRequire(modulePath);
  };
  try {
    return await run(await load(), join(folder, fileName), load);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
}
