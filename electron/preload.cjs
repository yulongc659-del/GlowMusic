'use strict';
const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('glowDesktop', {
  isElectron: true,
  platform: process.platform,
  version: '4.0.1',
  getAlwaysOnTop: () => ipcRenderer.invoke('glow:get-always-on-top'),
  setAlwaysOnTop: (enabled) => ipcRenderer.invoke('glow:set-always-on-top', Boolean(enabled)),
  hideToTray: () => ipcRenderer.invoke('glow:hide-to-tray'),
  setTitlebarTheme: (theme) => ipcRenderer.invoke('glow:set-titlebar-theme', theme === 'dark' ? 'dark' : 'light'),
  openExternal: (url) => ipcRenderer.invoke('glow:open-external', url),
  onTrayAction: (callback) => {
    if (typeof callback !== 'function') return () => {};
    const listener = (_event, action) => callback(action);
    ipcRenderer.on('glow:tray-action', listener);
    return () => ipcRenderer.removeListener('glow:tray-action', listener);
  },
});
