import { app, BrowserWindow, ipcMain, Menu, nativeImage, shell, Tray } from 'electron';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { startBridgeServer } from '../server/bridge.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PROJECT_ROOT = path.resolve(__dirname, '..');

// Enforce single instance so two Glow Music windows never fight over Windows SMTC
const gotLock = app.requestSingleInstanceLock();
if (!gotLock) {
  app.quit();
  process.exit(0);
}

app.setName('Glow Music');
if (process.platform === 'win32') {
  app.setAppUserModelId('com.glowmusic.desktop');
}

let mainWindow = null;
let tray = null;
let bridgeHandle = null;
let isQuitting = false;
let alwaysOnTop = false;

function resolveUnpackedAsset(...segments) {
  if (app.isPackaged) {
    const unpacked = path.join(process.resourcesPath, 'app.asar.unpacked', ...segments);
    if (fs.existsSync(unpacked)) return unpacked;
  }
  return path.join(PROJECT_ROOT, ...segments);
}

function resolveAppAsset(...segments) {
  return path.join(PROJECT_ROOT, ...segments);
}

function sendTrayAction(action) {
  if (!mainWindow || mainWindow.isDestroyed()) return;
  mainWindow.webContents.send('glow:tray-action', action);
}

function showAndFocusWindow() {
  if (!mainWindow || mainWindow.isDestroyed()) return;
  if (mainWindow.isMinimized()) mainWindow.restore();
  if (!mainWindow.isVisible()) mainWindow.show();
  mainWindow.focus();
}

function rebuildTrayMenu() {
  if (!tray) return;
  const menu = Menu.buildFromTemplate([
    {
      label: '显示 Glow Music',
      click: () => showAndFocusWindow(),
    },
    { type: 'separator' },
    {
      label: '播放 / 暂停',
      click: () => sendTrayAction('toggle-play'),
    },
    {
      label: '上一首',
      click: () => sendTrayAction('prev'),
    },
    {
      label: '下一首',
      click: () => sendTrayAction('next'),
    },
    { type: 'separator' },
    {
      label: '窗口置顶',
      type: 'checkbox',
      checked: alwaysOnTop,
      click: (item) => {
        alwaysOnTop = Boolean(item.checked);
        if (mainWindow && !mainWindow.isDestroyed()) {
          mainWindow.setAlwaysOnTop(alwaysOnTop);
        }
      },
    },
    {
      label: '最小化到托盘',
      click: () => {
        if (mainWindow && !mainWindow.isDestroyed()) mainWindow.hide();
      },
    },
    { type: 'separator' },
    {
      label: '退出 Glow Music',
      click: () => {
        isQuitting = true;
        app.quit();
      },
    },
  ]);
  tray.setContextMenu(menu);
}

function createTray() {
  const iconPng = resolveAppAsset('build', 'icon.png');
  const iconIco = resolveAppAsset('build', 'icon.ico');
  const iconPath = process.platform === 'win32'
    ? (fs.existsSync(iconIco) ? iconIco : iconPng)
    : (fs.existsSync(iconPng) ? iconPng : iconIco);
  if (!fs.existsSync(iconPath)) return;

  try {
    const img = process.platform === 'win32' && iconPath.endsWith('.ico')
      ? nativeImage.createFromPath(iconPath)
      : nativeImage.createFromPath(iconPath).resize({ width: 20, height: 20 });
    tray = new Tray(img);
    tray.setToolTip('Glow Music — 逐字歌词与桌面音乐播放器');
    tray.on('click', () => {
      if (!mainWindow || mainWindow.isDestroyed()) return;
      if (mainWindow.isVisible() && mainWindow.isFocused()) {
        mainWindow.hide();
      } else {
        showAndFocusWindow();
      }
    });
    tray.on('double-click', () => showAndFocusWindow());
    rebuildTrayMenu();
  } catch (err) {
    console.warn('[electron] Tray creation skipped:', err?.message || err);
    tray = null;
  }
}

function createMainWindow(startUrl) {
  const iconIco = resolveAppAsset('build', 'icon.ico');
  const win = new BrowserWindow({
    width: 1360,
    height: 860,
    minWidth: 940,
    minHeight: 620,
    title: 'Glow Music',
    icon: fs.existsSync(iconIco) ? iconIco : undefined,
    backgroundColor: '#ffffff',
    show: false,
    autoHideMenuBar: true,
    titleBarStyle: 'hidden',
    titleBarOverlay: {
      color: '#00000000',
      symbolColor: '#1c1c1e',
      height: 36,
    },
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: false,
      backgroundThrottling: false,
    },
  });

  win.setMenuBarVisibility(false);

  win.webContents.setWindowOpenHandler(({ url }) => {
    try {
      const parsed = new URL(url);
      if (parsed.protocol === 'https:' || parsed.protocol === 'http:' || parsed.protocol === 'music:') {
        void shell.openExternal(url);
      }
    } catch {}
    return { action: 'deny' };
  });

  win.once('ready-to-show', () => {
    win.show();
  });

  win.on('closed', () => {
    mainWindow = null;
  });

  void win.loadURL(startUrl);
  mainWindow = win;
}

async function shutdownBridge() {
  if (!bridgeHandle) return;
  const handle = bridgeHandle;
  bridgeHandle = null;
  try {
    await handle.close();
  } catch (err) {
    console.warn('[electron] Bridge shutdown warning:', err?.message || err);
  }
}

ipcMain.handle('glow:get-always-on-top', () => alwaysOnTop);
ipcMain.handle('glow:set-always-on-top', (_ev, next) => {
  alwaysOnTop = Boolean(next);
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.setAlwaysOnTop(alwaysOnTop);
  }
  rebuildTrayMenu();
  return alwaysOnTop;
});
ipcMain.handle('glow:hide-to-tray', () => {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.hide();
  }
  return true;
});
ipcMain.handle('glow:set-titlebar-theme', (_ev, theme) => {
  if (mainWindow && !mainWindow.isDestroyed()) {
    const isDark = theme === 'dark';
    try {
      mainWindow.setBackgroundColor(isDark ? '#08080a' : '#ffffff');
    } catch {}
    if (typeof mainWindow.setTitleBarOverlay === 'function') {
      try {
        mainWindow.setTitleBarOverlay({
          color: '#00000000',
          symbolColor: isDark ? '#eef1f7' : '#1c1c1e',
          height: 36,
        });
      } catch {}
    }
  }
  return true;
});
ipcMain.handle('glow:open-external', (_ev, url) => {
  try {
    const parsed = new URL(String(url || ''));
    if (parsed.protocol === 'https:' || parsed.protocol === 'http:' || parsed.protocol === 'music:') {
      return shell.openExternal(parsed.toString()).then(() => true);
    }
  } catch {}
  return false;
});

app.on('second-instance', () => {
  showAndFocusWindow();
});

process.on('uncaughtException', (err) => {
  try {
    const logPath = path.join(app.getPath('userData'), 'main-error.log');
    fs.appendFileSync(logPath, `[${new Date().toISOString()}] uncaughtException: ${err?.stack || err}\n`);
  } catch {}
  console.error('[electron] uncaughtException:', err);
});

process.on('unhandledRejection', (err) => {
  try {
    const logPath = path.join(app.getPath('userData'), 'main-error.log');
    fs.appendFileSync(logPath, `[${new Date().toISOString()}] unhandledRejection: ${err?.stack || err}\n`);
  } catch {}
  console.error('[electron] unhandledRejection:', err);
});

app.whenReady().then(async () => {
  const userDataDir = app.getPath('userData');
  const workerScriptPath = resolveUnpackedAsset('server', 'smtc-worker.ps1');
  const distDir = resolveAppAsset('dist');
  const devUrl = process.env.GLOW_DEV_URL || '';

  bridgeHandle = await startBridgeServer({
    port: Number(process.env.BRIDGE_PORT || 5174),
    host: '127.0.0.1',
    dataDir: userDataDir,
    workerScriptPath,
    staticDir: devUrl ? '' : distDir,
    allowPortFallback: !devUrl,
  });

  createTray();
  createMainWindow(devUrl || bridgeHandle.url);
});

app.on('window-all-closed', () => {
  isQuitting = true;
  app.quit();
});

app.on('before-quit', (event) => {
  if (!bridgeHandle) return;
  if (!isQuitting) {
    isQuitting = true;
  }
  event.preventDefault();
  void shutdownBridge().finally(() => {
    if (tray) {
      tray.destroy();
      tray = null;
    }
    app.exit(0);
  });
});
