import React, { useEffect, useRef, useState } from 'react';
import {
  CheckCircle2,
  Columns2,
  Download,
  FolderSync,
  Globe,
  KeyRound,
  LogOut,
  QrCode,
  Radio,
  RefreshCw,
  SlidersHorizontal,
  Smartphone,
  Sparkles,
  Upload,
} from 'lucide-react';
import { LYRIC_SOURCE_OPTIONS, type LyricSourcePref } from '../core/liveSync';
import {
  exportLibraryBackup,
  getArtworkProxyUrl,
  importLibraryBackup,
  logoutKugou,
  logoutNetease,
  logoutQq,
  pollKugouQr,
  pollNeteaseQr,
  pollQqQr,
  saveKugouCredentials,
  saveNeteaseCookie,
  saveQqCookie,
  startKugouQr,
  startNeteaseQr,
  startQqQr,
  STOREFRONT_OPTIONS,
  type AccountsState,
  type AppSettings,
  type KugouQuality,
  type MusicBackend,
  type NetEaseQuality,
  type PlatformLibrariesMap,
  type QQQuality,
  type StorefrontCode,
  type SyncPlatform,
} from '../core/musicPlatformApi';

interface SettingsViewProps {
  settings: AppSettings;
  accounts: AccountsState;
  showTranslation: boolean;
  favoritesCount: number;
  recentCount: number;
  platformLibraries?: PlatformLibrariesMap;
  refreshingPlatforms?: boolean;
  onUpdateSettings: (patch: Partial<AppSettings>) => Promise<void>;
  onToggleShowTranslation: () => void;
  onRefreshAccounts: () => Promise<void>;
  onRefreshLibrary: () => Promise<void>;
  onRefreshPlatformLibraries?: (platform?: SyncPlatform, force?: boolean) => Promise<void>;
  onOpenStageMode: (mode: 'dual' | 'phone' | 'lab') => void;
}

const NE_QUALITIES: { id: NetEaseQuality; label: string }[] = [
  { id: 'standard', label: '标准' },
  { id: 'exhigh', label: '极高 320k' },
  { id: 'lossless', label: '无损 FLAC' },
  { id: 'hires', label: 'Hi-Res' },
];

const QQ_QUALITIES: { id: QQQuality; label: string }[] = [
  { id: 'm4a', label: '标准 M4A' },
  { id: 'mp3_128', label: 'MP3 128k' },
  { id: 'mp3_320', label: 'HQ 320k' },
  { id: 'flac', label: '无损 FLAC' },
];

const KG_QUALITIES: { id: KugouQuality; label: string }[] = [
  { id: 'mp3_128', label: '标准 128k' },
  { id: 'mp3_320', label: 'HQ 320k' },
  { id: 'flac', label: '无损 FLAC' },
];

export const SettingsView: React.FC<SettingsViewProps> = ({
  settings,
  accounts,
  showTranslation,
  favoritesCount,
  recentCount,
  platformLibraries,
  refreshingPlatforms = false,
  onUpdateSettings,
  onToggleShowTranslation,
  onRefreshAccounts,
  onRefreshLibrary,
  onRefreshPlatformLibraries,
  onOpenStageMode,
}) => {
  const [qrUnikey, setQrUnikey] = useState('');
  const [qrDataUrl, setQrDataUrl] = useState('');
  const [qrStatusText, setQrStatusText] = useState('');
  const [qrCodeNum, setQrCodeNum] = useState(0);
  const [qrLoading, setQrLoading] = useState(false);

  const [neCookieInput, setNeCookieInput] = useState('');
  const [neMsg, setNeMsg] = useState('');
  const [neSaving, setNeSaving] = useState(false);

  const [qqCookieInput, setQqCookieInput] = useState('');
  const [qqMsg, setQqMsg] = useState('');
  const [qqSaving, setQqSaving] = useState(false);

  const [qqQrMode, setQqQrMode] = useState<'qq' | 'wx'>('qq');
  const [qqQrKey, setQqQrKey] = useState('');
  const [qqQrDataUrl, setQqQrDataUrl] = useState('');
  const [qqQrStatusText, setQqQrStatusText] = useState('');
  const [qqQrCodeNum, setQqQrCodeNum] = useState(0);
  const [qqQrLoading, setQqQrLoading] = useState(false);

  const [kgCredInput, setKgCredInput] = useState('');
  const [kgMsg, setKgMsg] = useState('');
  const [kgSaving, setKgSaving] = useState(false);
  const [kgQrKey, setKgQrKey] = useState('');
  const [kgQrDataUrl, setKgQrDataUrl] = useState('');
  const [kgQrStatusText, setKgQrStatusText] = useState('');
  const [kgQrCodeNum, setKgQrCodeNum] = useState(0);
  const [kgQrLoading, setKgQrLoading] = useState(false);

  const [libBusy, setLibBusy] = useState(false);
  const [libMsg, setLibMsg] = useState('');
  const importFileInputRef = useRef<HTMLInputElement | null>(null);

  const pollTimerRef = useRef<number | null>(null);
  const qqPollTimerRef = useRef<number | null>(null);
  const kgPollTimerRef = useRef<number | null>(null);
  const neQrSessionRef = useRef(0);
  const qqQrSessionRef = useRef(0);
  const kgQrSessionRef = useRef(0);

  const stopQrPolling = () => {
    neQrSessionRef.current += 1;
    if (pollTimerRef.current !== null) {
      window.clearTimeout(pollTimerRef.current);
      pollTimerRef.current = null;
    }
  };

  const stopQqQrPolling = () => {
    qqQrSessionRef.current += 1;
    if (qqPollTimerRef.current !== null) {
      window.clearTimeout(qqPollTimerRef.current);
      qqPollTimerRef.current = null;
    }
  };

  const stopKgQrPolling = () => {
    kgQrSessionRef.current += 1;
    if (kgPollTimerRef.current !== null) {
      window.clearTimeout(kgPollTimerRef.current);
      kgPollTimerRef.current = null;
    }
  };

  useEffect(
    () => () => {
      stopQrPolling();
      stopQqQrPolling();
      stopKgQrPolling();
    },
    []
  );

  const handleStartKgQr = async () => {
    stopKgQrPolling();
    const session = kgQrSessionRef.current;
    setKgQrLoading(true);
    setKgQrStatusText('正在向酷狗概念版申请登录二维码…');
    try {
      const res = await startKugouQr();
      if (kgQrSessionRef.current !== session) return;
      const key = res.key || res.unikey || '';
      if (!res.ok || !key || !res.qrDataUrl) {
        setKgQrStatusText(res.error || '生成酷狗二维码失败');
        setKgQrLoading(false);
        return;
      }
      setKgQrKey(key);
      setKgQrDataUrl(res.qrDataUrl);
      setKgQrCodeNum(801);
      setKgQrStatusText(res.message || '请使用「酷狗概念版」App 扫一扫登录');
      setKgQrLoading(false);

      let attempts = 0;
      const scheduleNext = () => {
        if (kgQrSessionRef.current !== session) return;
        if (attempts >= 120) {
          stopKgQrPolling();
          setKgQrStatusText('酷狗二维码已超时，请重新生成');
          return;
        }
        kgPollTimerRef.current = window.setTimeout(async () => {
          if (kgQrSessionRef.current !== session) return;
          attempts += 1;
          try {
            const p = await pollKugouQr(key);
            if (kgQrSessionRef.current !== session) return;
            setKgQrCodeNum(p.code);
            setKgQrStatusText(p.message);
            if (p.code === 803 && p.loggedIn) {
              stopKgQrPolling();
              setKgQrDataUrl('');
              setKgQrKey('');
              setKgMsg(p.account?.message || '酷狗概念版扫码登录成功！');
              await onRefreshAccounts();
              return;
            }
            if (p.code === 800) {
              stopKgQrPolling();
              return;
            }
          } catch {
            // keep polling on transient error
          }
          scheduleNext();
        }, 2000);
      };
      scheduleNext();
    } catch (err) {
      if (kgQrSessionRef.current !== session) return;
      setKgQrStatusText((err as Error).message || '请求酷狗二维码失败');
      setKgQrLoading(false);
    }
  };

  const handleSaveKgCredentials = async () => {
    if (!kgCredInput.trim()) return;
    setKgSaving(true);
    setKgMsg('');
    try {
      const res = await saveKugouCredentials(kgCredInput);
      if (res.ok && res.account?.loggedIn) {
        setKgCredInput('');
        setKgMsg(res.account.message || '酷狗概念版凭证验证成功');
        await onRefreshAccounts();
      } else {
        setKgMsg(res.error || res.account?.message || '酷狗凭证无效，请包含 token 与 userid');
      }
    } catch (err) {
      setKgMsg((err as Error).message || '保存失败');
    } finally {
      setKgSaving(false);
    }
  };

  const handleLogoutKg = async () => {
    stopKgQrPolling();
    setKgQrDataUrl('');
    setKgQrKey('');
    await logoutKugou();
    setKgMsg('已退出酷狗概念版账号并清理本机镜像缓存');
    await onRefreshAccounts();
  };

  // F30: 单飞串行轮询（响应返回后再调度下一次）+ 会话令牌校验，杜绝并发堆积与旧会话回写新界面
  const handleStartQr = async () => {
    stopQrPolling();
    const session = neQrSessionRef.current;
    setQrLoading(true);
    setQrStatusText('正在向网易云申请登录二维码…');
    try {
      const res = await startNeteaseQr();
      if (neQrSessionRef.current !== session) return;
      if (!res.ok || !res.unikey || !res.qrDataUrl) {
        setQrStatusText(res.error || '生成二维码失败');
        setQrLoading(false);
        return;
      }
      setQrUnikey(res.unikey);
      setQrDataUrl(res.qrDataUrl);
      setQrCodeNum(801);
      setQrStatusText(res.message || '请打开网易云音乐 App 扫一扫');
      setQrLoading(false);

      const unikey = res.unikey;
      let attempts = 0;
      const scheduleNext = () => {
        if (neQrSessionRef.current !== session) return;
        if (attempts >= 120) {
          stopQrPolling();
          setQrStatusText('二维码已超时，请重新生成');
          return;
        }
        pollTimerRef.current = window.setTimeout(async () => {
          pollTimerRef.current = null;
          if (neQrSessionRef.current !== session) return;
          attempts += 1;
          try {
            const poll = await pollNeteaseQr(unikey);
            if (neQrSessionRef.current !== session) return;
            setQrCodeNum(poll.code);
            setQrStatusText(poll.message);
            if (poll.code === 803) {
              stopQrPolling();
              setQrDataUrl('');
              setQrUnikey('');
              setNeMsg(poll.account?.message || '网易云扫码登录成功！');
              await onRefreshAccounts();
              return;
            }
            if (poll.code === 800) {
              stopQrPolling();
              return;
            }
          } catch {
            // keep polling briefly
          }
          scheduleNext();
        }, 2200);
      };
      scheduleNext();
    } catch (err) {
      if (neQrSessionRef.current !== session) return;
      setQrStatusText((err as Error).message || '请求二维码失败');
      setQrLoading(false);
    }
  };

  const handleSaveNeCookie = async () => {
    if (!neCookieInput.trim()) return;
    setNeSaving(true);
    setNeMsg('');
    try {
      const res = await saveNeteaseCookie(neCookieInput);
      if (res.ok) {
        setNeCookieInput('');
        setNeMsg(res.account?.message || '网易云账号已绑定');
        await onRefreshAccounts();
      } else {
        setNeMsg(res.error || res.account?.message || 'Cookie 验证未通过');
      }
    } catch (err) {
      setNeMsg((err as Error).message || '验证失败');
    } finally {
      setNeSaving(false);
    }
  };

  const handleLogoutNe = async () => {
    stopQrPolling();
    setQrDataUrl('');
    await logoutNetease();
    setNeMsg('已退出网易云账号');
    await onRefreshAccounts();
  };

  const handleStartQqQr = async (mode: 'qq' | 'wx') => {
    stopQqQrPolling();
    const session = qqQrSessionRef.current;
    setQqQrMode(mode);
    setQqQrLoading(true);
    setQqMsg('');
    setQqQrStatusText(mode === 'wx' ? '正在申请微信登录二维码…' : '正在申请手机 QQ 登录二维码…');
    try {
      const res = await startQqQr(mode);
      if (qqQrSessionRef.current !== session) return;
      if (!res.ok || !res.key || !res.qrDataUrl) {
        setQqQrStatusText(res.error || '生成二维码失败');
        setQqQrLoading(false);
        return;
      }
      setQqQrKey(res.key);
      setQqQrDataUrl(res.qrDataUrl);
      setQqQrCodeNum(801);
      setQqQrStatusText(res.message || (mode === 'wx' ? '请使用微信扫一扫' : '请使用手机 QQ 扫一扫'));
      setQqQrLoading(false);

      const sessionKey = res.key;
      let attempts = 0;
      const scheduleNext = () => {
        if (qqQrSessionRef.current !== session) return;
        if (attempts >= 120) {
          stopQqQrPolling();
          setQqQrStatusText('二维码已超时，请重新生成');
          return;
        }
        qqPollTimerRef.current = window.setTimeout(async () => {
          qqPollTimerRef.current = null;
          if (qqQrSessionRef.current !== session) return;
          attempts += 1;
          try {
            const poll = await pollQqQr(sessionKey);
            if (qqQrSessionRef.current !== session) return;
            setQqQrCodeNum(poll.code);
            setQqQrStatusText(poll.message);
            if (poll.code === 803) {
              stopQqQrPolling();
              setQqQrDataUrl('');
              setQqQrKey('');
              setQqMsg(poll.account?.message || 'QQ 音乐扫码登录成功！');
              await onRefreshAccounts();
              return;
            }
            if (poll.code === 800) {
              stopQqQrPolling();
              return;
            }
          } catch {
            // keep polling briefly
          }
          scheduleNext();
        }, 2200);
      };
      scheduleNext();
    } catch (err) {
      if (qqQrSessionRef.current !== session) return;
      setQqQrStatusText((err as Error).message || '请求二维码失败');
      setQqQrLoading(false);
    }
  };

  const handleSaveQqCookie = async () => {
    if (!qqCookieInput.trim()) return;
    setQqSaving(true);
    setQqMsg('');
    try {
      const res = await saveQqCookie(qqCookieInput);
      if (res.ok) {
        setQqCookieInput('');
        setQqMsg(res.account?.message || 'QQ 音乐账号已绑定');
        await onRefreshAccounts();
      } else {
        setQqMsg(res.error || res.account?.message || 'Cookie 验证未通过');
      }
    } catch (err) {
      setQqMsg((err as Error).message || '验证失败');
    } finally {
      setQqSaving(false);
    }
  };

  const handleLogoutQq = async () => {
    stopQqQrPolling();
    setQqQrDataUrl('');
    setQqQrKey('');
    await logoutQq();
    setQqMsg('已清除 QQ 音乐账号绑定');
    await onRefreshAccounts();
  };

  const handleExportLibrary = async () => {
    setLibBusy(true);
    setLibMsg('');
    try {
      const bundle = await exportLibraryBackup();
      const jsonText = JSON.stringify(bundle, null, 2);
      const blob = new Blob([jsonText], { type: 'application/json;charset=utf-8' });
      const url = URL.createObjectURL(blob);
      const dateStr = new Date().toISOString().slice(0, 10);
      const a = document.createElement('a');
      a.href = url;
      a.download = `am-lyric-library-backup-${dateStr}.json`;
      document.body.appendChild(a);
      a.click();
      document.body.removeChild(a);
      URL.revokeObjectURL(url);
      setLibMsg(
        `已导出 ${bundle.favorites?.length ?? 0} 首收藏与 ${bundle.recent?.length ?? 0} 条最近播放记录（可直接隔空投送到 Mac / iPhone）`
      );
    } catch (err) {
      setLibMsg((err as Error).message || '导出备份失败');
    } finally {
      setLibBusy(false);
    }
  };

  const handleImportLibraryFile = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = '';
    if (!file) return;
    setLibBusy(true);
    setLibMsg('');
    try {
      const text = await file.text();
      const parsed = JSON.parse(text);
      const res = await importLibraryBackup(parsed, 'merge');
      if (!res.ok) {
        setLibMsg(res.error || '导入失败：请确认选择的是有效的资料库备份 JSON');
      } else {
        await onRefreshLibrary();
        setLibMsg(
          `合并导入成功：新增 ${res.addedFavorites ?? 0} 首收藏、${res.addedRecent ?? 0} 条最近播放（当前共 ${res.totalFavorites ?? 0} 首收藏 / ${res.totalRecent ?? 0} 条历史）`
        );
      }
    } catch (err) {
      setLibMsg(`解析备份文件失败：${(err as Error).message || '非有效 JSON 文件'}`);
    } finally {
      setLibBusy(false);
    }
  };

  const setBackend = (activeBackend: MusicBackend) => void onUpdateSettings({ activeBackend });
  const setStorefront = (storefront: StorefrontCode) => void onUpdateSettings({ storefront });
  const setLyricPref = (lyricSourcePref: LyricSourcePref) =>
    void onUpdateSettings({ lyricSourcePref });

  return (
    <div className="pl-content-scroll pl-settings-page">
      <div className="pl-page-header">
        <div>
          <h1 className="pl-page-title">设置</h1>
          <div className="pl-page-sub">播放后端、音乐平台账号绑定、内容地区与多源逐字歌词策略</div>
        </div>
        <div className="pl-header-actions">
          <button type="button" className="pl-ghost-pill" onClick={() => onOpenStageMode('dual')}>
            <Columns2 size={14} />
            <span>双栏歌词</span>
          </button>
          <button type="button" className="pl-ghost-pill" onClick={() => onOpenStageMode('phone')}>
            <Smartphone size={14} />
            <span>竖屏预览</span>
          </button>
          <button type="button" className="pl-ghost-pill" onClick={() => onOpenStageMode('lab')}>
            <SlidersHorizontal size={14} />
            <span>独立实验室</span>
          </button>
        </div>
      </div>

      {/* 1. Playback Backend & Region */}
      <section className="st-card">
        <div className="st-card-title">
          <Radio size={15} />
          <span>播放后端与音乐源</span>
        </div>
        <div className="st-seg-row">
          {(
            [
              { id: 'smtc', label: 'Apple Music 联动 (SMTC)' },
              { id: 'netease', label: '网易云音乐' },
              { id: 'qq', label: 'QQ 音乐' },
            ] as const
          ).map((b) => (
            <button
              key={b.id}
              type="button"
              className={`st-seg-btn ${settings.activeBackend === b.id ? 'active' : ''}`}
              onClick={() => setBackend(b.id)}
            >
              {b.label}
            </button>
          ))}
        </div>
        <div className="st-hint">
          Apple Music 联动模式直接同步本机 Windows / macOS 官方客户端无损音频；网易云 / QQ 音乐模式可在本应用内直接浏览歌单、搜索并播放音频流，所有模式共用同一套 WebGL2 逐字歌词引擎。
        </div>

        <div className="st-divider" />

        <div className="st-row-between">
          <div>
            <div className="st-field-label">
              <Globe size={14} />
              <span>内容地区 (Storefront)</span>
            </div>
            <div className="st-field-sub">决定跨区英文/中文元数据本地化与 iTunes 检索优先地区</div>
          </div>
          <div className="st-chip-group">
            {STOREFRONT_OPTIONS.map((sf) => (
              <button
                key={sf.code}
                type="button"
                className={`st-chip ${settings.storefront === sf.code ? 'active' : ''}`}
                onClick={() => setStorefront(sf.code)}
              >
                {sf.label}
              </button>
            ))}
          </div>
        </div>
      </section>

      {/* 2. Lyrics Matching Engine v5 */}
      <section className="st-card">
        <div className="st-card-title">
          <Sparkles size={15} />
          <span>多源逐字歌词引擎 (v5)</span>
        </div>

        <div className="st-row-between wrap">
          <div>
            <div className="st-field-label">默认歌词源偏好</div>
            <div className="st-field-sub">
              自动最优按 TTML 精校 → QQ QRC → 酷狗 KRC → 网易云 YRC → 汽水 → LRCLIB 逐级择优，也可在歌词页右下角随时一键切源
            </div>
          </div>
          <div className="st-chip-group">
            {LYRIC_SOURCE_OPTIONS.map((opt) => (
              <button
                key={opt.id}
                type="button"
                className={`st-chip ${settings.lyricSourcePref === opt.id ? 'active' : ''}`}
                onClick={() => setLyricPref(opt.id)}
              >
                {opt.shortLabel}
              </button>
            ))}
          </div>
        </div>

        <div className="st-divider" />

        <div className="st-row-between">
          <div>
            <div className="st-field-label">跨源自动补全中文翻译</div>
            <div className="st-field-sub">
              当 TTML / QQ / 酷狗 / LRCLIB 英文或日韩逐字歌词缺少译文时，自动通过 O(L+T) 单调时间轴对齐从网易云补全中文翻译
            </div>
          </div>
          <button
            type="button"
            className={`st-switch ${settings.autoBackfillTranslation ? 'on' : ''}`}
            onClick={() =>
              void onUpdateSettings({ autoBackfillTranslation: !settings.autoBackfillTranslation })
            }
            aria-label="切换跨源自动补全翻译"
          >
            <span className="st-switch-thumb" />
          </button>
        </div>

        <div className="st-row-between">
          <div>
            <div className="st-field-label">默认显示双语翻译</div>
            <div className="st-field-sub">在歌词舞台中默认渲染中文翻译行</div>
          </div>
          <button
            type="button"
            className={`st-switch ${showTranslation ? 'on' : ''}`}
            onClick={onToggleShowTranslation}
            aria-label="切换显示双语翻译"
          >
            <span className="st-switch-thumb" />
          </button>
        </div>

        <div className="st-divider" />

        <div className="st-row-between wrap">
          <div>
            <div className="st-field-label">Apple Music 联动时轴补偿 (SMTC)</div>
            <div className="st-field-sub">
              仅作用于 Windows SMTC / macOS Music.app 联动（不影响网易云 / QQ 内置播放）。若歌词偏慢请调正（+），偏快请调负（-），已内置整秒滚转相位校准
            </div>
          </div>
          <div className="st-chip-group">
            <button
              type="button"
              className="st-chip"
              onClick={() =>
                void onUpdateSettings({
                  smtcLyricOffsetSec: Math.max(
                    -3.0,
                    Math.round(((settings.smtcLyricOffsetSec || 0) - 0.1) * 100) / 100
                  ),
                })
              }
              title="歌词延后 0.10s"
            >
              -0.10s
            </button>
            <button
              type="button"
              className={`st-chip ${(settings.smtcLyricOffsetSec || 0) !== 0 ? 'active' : ''}`}
              onClick={() => void onUpdateSettings({ smtcLyricOffsetSec: 0 })}
              title="点击归零"
            >
              {(settings.smtcLyricOffsetSec || 0) >= 0 ? '+' : ''}
              {(settings.smtcLyricOffsetSec || 0).toFixed(2)}s
            </button>
            <button
              type="button"
              className="st-chip"
              onClick={() =>
                void onUpdateSettings({
                  smtcLyricOffsetSec: Math.min(
                    3.0,
                    Math.round(((settings.smtcLyricOffsetSec || 0) + 0.1) * 100) / 100
                  ),
                })
              }
              title="歌词提前 0.10s"
            >
              +0.10s
            </button>
          </div>
        </div>
      </section>

      {/* 3. NetEase Account Binding */}
      <section className="st-card">
        <div className="st-card-head-row">
          <div className="st-card-title">
            <QrCode size={15} />
            <span>网易云音乐账号绑定</span>
          </div>
          <div className="st-account-actions">
            {accounts.netease.loggedIn && (
              <button type="button" className="st-danger-btn" onClick={handleLogoutNe}>
                <LogOut size={13} />
                <span>退出登录</span>
              </button>
            )}
          </div>
        </div>

        <div className={`st-account-banner ${accounts.netease.loggedIn ? 'connected' : ''}`}>
          {accounts.netease.avatarUrl ? (
            <img
              className="st-avatar"
              src={getArtworkProxyUrl(accounts.netease.avatarUrl)}
              alt={accounts.netease.nickname}
            />
          ) : (
            <div className="st-avatar placeholder">网</div>
          )}
          <div className="st-account-info">
            <div className="st-account-name">
              {accounts.netease.loggedIn ? accounts.netease.nickname : '未登录网易云账号'}
              {accounts.netease.loggedIn && accounts.netease.vipLabel && (
                <span className={`st-vip-tag ${accounts.netease.isVip ? 'vip' : ''}`}>
                  {accounts.netease.vipLabel}
                </span>
              )}
            </div>
            <div className="st-account-msg">{neMsg || accounts.netease.message}</div>
          </div>
          <button
            type="button"
            className="pl-accent-btn"
            onClick={handleStartQr}
            disabled={qrLoading}
          >
            <QrCode size={14} />
            <span>{qrDataUrl ? '刷新二维码' : 'App 扫码登录'}</span>
          </button>
        </div>

        {qrDataUrl && (
          <div className="st-qr-box">
            <img className="st-qr-img" src={qrDataUrl} alt="网易云登录二维码" />
            <div className="st-qr-meta">
              <div className="st-qr-title">使用手机「网易云音乐」扫一扫</div>
              <div className={`st-qr-status ${qrCodeNum === 802 ? 'confirmed' : ''}`}>
                {qrStatusText}
              </div>
              {qrCodeNum === 800 && (
                <button type="button" className="pl-ghost-pill" onClick={handleStartQr}>
                  <RefreshCw size={13} />
                  <span>重新获取二维码</span>
                </button>
              )}
              {qrUnikey && (
                <div className="st-qr-note">登录凭据仅保存在本机 server/.app-settings.json，不上传任何第三方服务器</div>
              )}
            </div>
          </div>
        )}

        <div className="st-cookie-form">
          <input
            type="password"
            className="st-input"
            placeholder="或直接粘贴网易云 MUSIC_U / 完整 Cookie（自动解析格式化）"
            value={neCookieInput}
            onChange={(e) => setNeCookieInput(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') void handleSaveNeCookie();
            }}
          />
          <button
            type="button"
            className="pl-ghost-pill"
            disabled={neSaving || !neCookieInput.trim()}
            onClick={handleSaveNeCookie}
          >
            <CheckCircle2 size={14} />
            <span>{neSaving ? '验证中…' : '保存 Cookie'}</span>
          </button>
        </div>

        <div className="st-row-between">
          <span className="st-field-label">网易云默认播放音质</span>
          <div className="st-chip-group">
            {NE_QUALITIES.map((q) => (
              <button
                key={q.id}
                type="button"
                className={`st-chip ${settings.neteaseQuality === q.id ? 'active' : ''}`}
                onClick={() => void onUpdateSettings({ neteaseQuality: q.id })}
              >
                {q.label}
              </button>
            ))}
          </div>
        </div>
      </section>

      {/* 4. QQ Music Account Binding */}
      <section className="st-card">
        <div className="st-card-head-row">
          <div className="st-card-title">
            <KeyRound size={15} />
            <span>QQ 音乐账号绑定</span>
          </div>
          {accounts.qq.loggedIn && (
            <button type="button" className="st-danger-btn" onClick={handleLogoutQq}>
              <LogOut size={13} />
              <span>清除绑定</span>
            </button>
          )}
        </div>

        <div className={`st-account-banner ${accounts.qq.loggedIn ? 'connected' : ''}`}>
          {accounts.qq.avatarUrl ? (
            <img
              className="st-avatar"
              src={getArtworkProxyUrl(accounts.qq.avatarUrl)}
              alt={accounts.qq.nickname}
            />
          ) : (
            <div className="st-avatar placeholder qq">Q</div>
          )}
          <div className="st-account-info">
            <div className="st-account-name">
              {accounts.qq.loggedIn ? accounts.qq.nickname : '未登录 QQ 音乐账号'}
              {accounts.qq.loggedIn && accounts.qq.hasKey && (
                <span className="st-vip-tag qq">已鉴权</span>
              )}
            </div>
            <div className="st-account-msg">{qqMsg || accounts.qq.message}</div>
          </div>
          <div className="st-qr-actions-row">
            <button
              type="button"
              className="pl-accent-btn qq-btn"
              onClick={() => void handleStartQqQr('qq')}
              disabled={qqQrLoading}
            >
              <QrCode size={14} />
              <span>{qqQrDataUrl && qqQrMode === 'qq' ? '刷新 QQ 码' : 'QQ 扫码'}</span>
            </button>
            <button
              type="button"
              className="pl-ghost-pill wx-btn"
              onClick={() => void handleStartQqQr('wx')}
              disabled={qqQrLoading}
            >
              <QrCode size={14} />
              <span>{qqQrDataUrl && qqQrMode === 'wx' ? '刷新微信码' : '微信扫码'}</span>
            </button>
          </div>
        </div>

        {qqQrDataUrl && (
          <div className="st-qr-box">
            <img
              className="st-qr-img"
              src={qqQrDataUrl}
              alt={qqQrMode === 'wx' ? '微信扫码登录 QQ 音乐' : '手机 QQ 扫码登录 QQ 音乐'}
            />
            <div className="st-qr-meta">
              <div className="st-qr-title">
                {qqQrMode === 'wx' ? '使用手机「微信」扫一扫' : '使用手机「QQ」扫一扫'}
              </div>
              <div className={`st-qr-status ${qqQrCodeNum === 802 ? 'confirmed' : ''}`}>
                {qqQrStatusText}
              </div>
              {qqQrCodeNum === 800 && (
                <button
                  type="button"
                  className="pl-ghost-pill"
                  onClick={() => void handleStartQqQr(qqQrMode)}
                >
                  <RefreshCw size={13} />
                  <span>重新获取二维码</span>
                </button>
              )}
              {qqQrKey && (
                <div className="st-qr-note">
                  登录凭证仅保存在本机 server/.app-settings.json，登录后自动同步「我喜欢」歌单并解锁绿钻高品/无损音质
                </div>
              )}
            </div>
          </div>
        )}

        <div className="st-cookie-form">
          <input
            type="password"
            className="st-input"
            placeholder="从 y.qq.com 登录后复制包含 uin 与 qm_keyst 的 Cookie 粘贴于此"
            value={qqCookieInput}
            onChange={(e) => setQqCookieInput(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') void handleSaveQqCookie();
            }}
          />
          <button
            type="button"
            className="pl-ghost-pill"
            disabled={qqSaving || !qqCookieInput.trim()}
            onClick={handleSaveQqCookie}
          >
            <CheckCircle2 size={14} />
            <span>{qqSaving ? '验证中…' : '验证并保存'}</span>
          </button>
        </div>

        <div className="st-row-between">
          <span className="st-field-label">QQ 音乐默认播放音质</span>
          <div className="st-chip-group">
            {QQ_QUALITIES.map((q) => (
              <button
                key={q.id}
                type="button"
                className={`st-chip ${settings.qqQuality === q.id ? 'active' : ''}`}
                onClick={() => void onUpdateSettings({ qqQuality: q.id })}
              >
                {q.label}
              </button>
            ))}
          </div>
        </div>
      </section>

      {/* 4.5 Kugou Concept Account Binding */}
      <section className="st-card">
        <div className="st-card-head-row">
          <div className="st-card-title">
            <QrCode size={15} />
            <span>酷狗概念版账号绑定</span>
          </div>
          {accounts.kugou?.loggedIn && (
            <button type="button" className="st-danger-btn" onClick={() => void handleLogoutKg()}>
              <LogOut size={13} />
              <span>退出登录</span>
            </button>
          )}
        </div>

        <div className={`st-account-banner ${accounts.kugou?.loggedIn ? 'connected' : ''}`}>
          {accounts.kugou?.avatarUrl ? (
            <img
              className="st-avatar"
              src={getArtworkProxyUrl(accounts.kugou.avatarUrl)}
              alt={accounts.kugou.nickname}
            />
          ) : (
            <div className="st-avatar placeholder">酷</div>
          )}
          <div className="st-account-info">
            <div className="st-account-name">
              {accounts.kugou?.loggedIn ? accounts.kugou.nickname : '未登录酷狗概念版账号'}
              {accounts.kugou?.loggedIn && accounts.kugou.vipLabel && (
                <span className={`st-vip-tag ${accounts.kugou.isVip ? 'vip' : ''}`}>
                  {accounts.kugou.vipLabel}
                </span>
              )}
            </div>
            <div className="st-account-msg">
              {kgMsg || accounts.kugou?.message || '扫码登录酷狗概念版后自动同步「我喜欢」与自建/收藏歌单'}
            </div>
          </div>
          <button
            type="button"
            className="pl-accent-btn"
            onClick={() => void handleStartKgQr()}
            disabled={kgQrLoading}
          >
            <QrCode size={14} />
            <span>{kgQrDataUrl ? '刷新二维码' : '概念版扫码'}</span>
          </button>
        </div>

        {kgQrDataUrl && (
          <div className="st-qr-box">
            <img className="st-qr-img" src={kgQrDataUrl} alt="酷狗概念版登录二维码" />
            <div className="st-qr-meta">
              <div className="st-qr-title">使用手机「酷狗概念版」扫一扫</div>
              <div className={`st-qr-status ${kgQrCodeNum === 802 ? 'confirmed' : ''}`}>
                {kgQrStatusText}
              </div>
              {kgQrCodeNum === 800 && (
                <button type="button" className="pl-ghost-pill" onClick={() => void handleStartKgQr()}>
                  <RefreshCw size={13} />
                  <span>重新获取二维码</span>
                </button>
              )}
              {kgQrKey && (
                <div className="st-qr-note">
                  登录后自动同步酷狗「我喜欢」全量曲目（最高 5000 首）并支持星标红心双向同步
                </div>
              )}
            </div>
          </div>
        )}

        <div className="st-cookie-form">
          <input
            type="password"
            className="st-input"
            placeholder="或直接粘贴酷狗概念版凭证（token=...; userid=... 或 JSON）"
            value={kgCredInput}
            onChange={(e) => setKgCredInput(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') void handleSaveKgCredentials();
            }}
          />
          <button
            type="button"
            className="pl-ghost-pill"
            disabled={kgSaving || !kgCredInput.trim()}
            onClick={() => void handleSaveKgCredentials()}
          >
            <CheckCircle2 size={14} />
            <span>{kgSaving ? '验证中…' : '保存凭证'}</span>
          </button>
        </div>

        <div className="st-row-between">
          <span className="st-field-label">酷狗概念版默认播放音质</span>
          <div className="st-chip-group">
            {KG_QUALITIES.map((q) => (
              <button
                key={q.id}
                type="button"
                className={`st-chip ${(settings.kugouQuality || 'flac') === q.id ? 'active' : ''}`}
                onClick={() => void onUpdateSettings({ kugouQuality: q.id })}
              >
                {q.label}
              </button>
            ))}
          </div>
        </div>
      </section>

      {/* 4.8 Tri-Platform Liked Playlist Bidirectional Sync */}
      <section className="st-card">
        <div className="st-card-head-row">
          <div className="st-card-title">
            <RefreshCw size={15} className={refreshingPlatforms ? 'pl-spin' : ''} />
            <span>三端喜欢歌单双向同步（对齐 iOS v4.0.1）</span>
          </div>
          {onRefreshPlatformLibraries && (
            <button
              type="button"
              className="pl-ghost-pill"
              disabled={refreshingPlatforms}
              onClick={() => void onRefreshPlatformLibraries(undefined, true)}
            >
              <RefreshCw size={13} className={refreshingPlatforms ? 'pl-spin' : ''} />
              <span>{refreshingPlatforms ? '同步中…' : '立即同步全部平台'}</span>
            </button>
          )}
        </div>

        {([
          {
            id: 'netease' as SyncPlatform,
            label: '网易云音乐 · 我喜欢',
            loggedIn: accounts.netease.loggedIn,
            enabled: settings.favoriteSync?.netease !== false,
            settingKey: 'favoriteSyncNetease' as const,
          },
          {
            id: 'qq' as SyncPlatform,
            label: 'QQ 音乐 · 我喜欢',
            loggedIn: accounts.qq.loggedIn,
            enabled: settings.favoriteSync?.qq !== false,
            settingKey: 'favoriteSyncQq' as const,
          },
          {
            id: 'kugou' as SyncPlatform,
            label: '酷狗概念版 · 我喜欢',
            loggedIn: Boolean(accounts.kugou?.loggedIn),
            enabled: settings.favoriteSync?.kugou !== false,
            settingKey: 'favoriteSyncKugou' as const,
          },
        ]).map((row) => {
          const entry = platformLibraries?.[row.id];
          const count = entry?.snapshot?.likedTracks?.length ?? 0;
          const cov = entry?.snapshot?.coverage;
          const statusSub = !row.loggedIn
            ? '未登录，请先在上方绑定账号'
            : entry?.error
              ? `上次同步异常：${entry.error}`
              : entry?.snapshot
                ? `已同步 ${count} 首${cov === 'capped' ? '（上限 5000）' : cov === 'partial' ? '（部分）' : ''} · 点亮 ★ 自动写入原平台`
                : '已登录，等待拉取喜欢歌单镜像';
          return (
            <div key={row.id} className="st-row-between">
              <div>
                <div className="st-field-label">{row.label}</div>
                <div className="st-field-sub">{statusSub}</div>
              </div>
              <button
                type="button"
                className={`st-switch ${row.enabled ? 'on' : ''}`}
                onClick={() => void onUpdateSettings({ [row.settingKey]: !row.enabled })}
                aria-label={`切换${row.label}自动同步`}
              >
                <span className="st-switch-thumb" />
              </button>
            </div>
          );
        })}
      </section>

      {/* 5. Library Backup & Cross-Device Migration */}
      <section className="st-card">
        <div className="st-card-head-row">
          <div className="st-card-title">
            <FolderSync size={15} />
            <span>资料库与收藏备份（Windows / Mac / iOS 迁移）</span>
          </div>
          <span className="st-vip-tag">
            已收藏 {favoritesCount} 首 · 最近播放 {recentCount} 首
          </span>
        </div>

        <div className="st-row-between wrap">
          <div>
            <div className="st-field-label">本地收藏与播放历史一键导出 / 合并导入</div>
            <div className="st-field-sub">
              备份 JSON 仅包含歌曲收藏与最近播放元数据（不含任何账号 Cookie/Token），可安全通过微信或隔空投送导入到 Mac 与 iOS 26 端
            </div>
          </div>
          <div className="st-qr-actions-row">
            <button
              type="button"
              className="pl-accent-btn"
              onClick={() => void handleExportLibrary()}
              disabled={libBusy}
            >
              <Download size={14} />
              <span>导出备份 (.json)</span>
            </button>
            <button
              type="button"
              className="pl-ghost-pill"
              onClick={() => importFileInputRef.current?.click()}
              disabled={libBusy}
            >
              <Upload size={14} />
              <span>导入合并 (.json)</span>
            </button>
            <input
              ref={importFileInputRef}
              type="file"
              accept=".json,application/json"
              style={{ display: 'none' }}
              onChange={(e) => void handleImportLibraryFile(e)}
            />
          </div>
        </div>

        {libMsg && <div className="st-hint">{libMsg}</div>}
      </section>
    </div>
  );
};
