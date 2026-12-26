/// <reference types="vite/client" />

declare module '*.glsl?raw' {
  const src: string;
  export default src;
}

export interface GlowDesktopBridge {
  isElectron: boolean;
  platform: string;
  version: string;
  getAlwaysOnTop: () => Promise<boolean>;
  setAlwaysOnTop: (enabled: boolean) => Promise<boolean>;
  hideToTray: () => Promise<boolean>;
  setTitlebarTheme?: (theme: 'light' | 'dark') => Promise<boolean>;
  openExternal: (url: string) => Promise<boolean>;
  onTrayAction: (callback: (action: 'toggle-play' | 'prev' | 'next') => void) => () => void;
}

declare global {
  interface Window {
    glowDesktop?: GlowDesktopBridge;
  }
}
