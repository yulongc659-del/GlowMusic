import React, { useRef, useState } from 'react';
import {
  Download,
  Plus,
  RefreshCw,
  RotateCcw,
  Settings,
  Sparkles,
  Trash2,
  Upload,
} from 'lucide-react';
import {
  buildSwiftMigrationExport,
  FLUID_VELVET_PRESETS,
  MIN_ENGLISH_LONG_NOTE_DURATION_SEC,
  type EngineConfig,
  type ZhTriggerMode,
} from '../core/config';
import type { LiveSyncStatus } from '../core/liveSync';
import {
  normalizeManualGlowText,
  type ManualGlowLine,
  type ManualGlowMark,
} from '../core/lyrics/manualGlow';
import type { LyricTrack } from '../core/lyrics/types';

interface TuningPageProps {
  config: EngineConfig;
  showTranslation: boolean;
  liveStatus: LiveSyncStatus;
  tracks: LyricTrack[];
  activeTrackId: string;
  manualGlowTrackKey: string;
  manualGlowLines: ReadonlyMap<string, ManualGlowLine>;
  manualGlowMarks: readonly ManualGlowMark[];
  dropHint: string | null;
  diagnosticSlot: React.ReactNode;
  onChangeConfig: (patch: Partial<EngineConfig>) => void;
  onResetConfig: () => void;
  onToggleShowTranslation: () => void;
  onChangeLyricOffset: (offsetSec: number) => void;
  onToggleLiveSync: () => void;
  onRefetchLiveLyrics: () => void;
  onSelectTrack: (trackId: string) => void;
  onDropFiles: (files: FileList) => void;
  onManualGlowMark: (mark: ManualGlowMark, enabled: boolean) => void;
  onOpenManualGlowModal?: () => void;
  onOpenLyricsPreview: () => void;
  onOpenSettings: () => void;
}

interface AppleSliderRowProps {
  label: string;
  value: number;
  min: number;
  max: number;
  step: number;
  displayValue: string;
  accentValue?: boolean;
  onChange: (val: number) => void;
}

const AppleSliderRow: React.FC<AppleSliderRowProps> = ({
  label,
  value,
  min,
  max,
  step,
  displayValue,
  accentValue = false,
  onChange,
}) => {
  const clamped = Math.max(min, Math.min(max, value));
  const pct = max > min ? ((clamped - min) / (max - min)) * 100 : 0;
  return (
    <div className="tp-slider-row">
      <div className="tp-slider-meta">
        <span className="tp-row-label">{label}</span>
        <span className={`tp-slider-val ${accentValue ? 'accent' : ''}`}>{displayValue}</span>
      </div>
      <input
        type="range"
        aria-label={label}
        className="tp-range"
        min={min}
        max={max}
        step={step}
        value={clamped}
        style={{ '--range-pct': `${pct.toFixed(2)}%` } as React.CSSProperties}
        onChange={(e) => onChange(parseFloat(e.target.value))}
      />
    </div>
  );
};

const ZH_MODES: { value: ZhTriggerMode; label: string }[] = [
  { value: 'unit', label: '整段连续' },
  { value: 'phrase', label: '语义词块' },
  { value: 'char', label: '单字独立' },
];

export const TuningPage: React.FC<TuningPageProps> = ({
  config,
  showTranslation,
  liveStatus,
  tracks,
  activeTrackId,
  manualGlowTrackKey,
  manualGlowLines,
  manualGlowMarks,
  dropHint,
  diagnosticSlot,
  onChangeConfig,
  onResetConfig,
  onToggleShowTranslation,
  onChangeLyricOffset,
  onToggleLiveSync,
  onRefetchLiveLyrics,
  onSelectTrack,
  onDropFiles,
  onManualGlowMark,
  onOpenManualGlowModal,
  onOpenLyricsPreview,
  onOpenSettings,
}) => {
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const [feedbackMsg, setFeedbackMsg] = useState('');
  const [newLineText, setNewLineText] = useState('');
  const [newPhraseText, setNewPhraseText] = useState('');

  const dampingRatio = config.springDamping / (2 * Math.sqrt(Math.max(1, config.springStiffness)));

  const flashFeedback = (msg: string) => {
    setFeedbackMsg(msg);
    window.setTimeout(() => {
      setFeedbackMsg((cur) => (cur === msg ? '' : cur));
    }, 3000);
  };

  const handleExportJson = () => {
    const payload = buildSwiftMigrationExport(config);
    const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `glow-music-engine-config-${Date.now()}.json`;
    a.click();
    URL.revokeObjectURL(url);
    flashFeedback('已导出当前引擎参数 JSON');
  };

  const handleAddManualMark = () => {
    const lineText = newLineText.trim();
    if (!lineText) return;
    const lineKey = normalizeManualGlowText(lineText);
    if (!lineKey) return;
    onManualGlowMark({ lineKey, phrase: newPhraseText.trim() }, true);
    setNewLineText('');
    setNewPhraseText('');
    flashFeedback('已添加手动长音光效标记并实时同步到歌词舞台');
  };

  return (
    <div className="tp-page-scroll">
      <div className="tp-topbar">
        <h1 className="tp-page-title">调参</h1>
        <button
          type="button"
          className="pl-gear-circle-btn"
          onClick={onOpenSettings}
          title="账号与播放器设置"
          aria-label="播放器设置"
        >
          <Settings size={18} />
        </button>
      </div>

      <div className="tp-container">
        {/* Top Hero Action Row (1:1 iPad TuningView) */}
        <div className="tp-hero-actions">
          <button type="button" className="tp-primary-cta" onClick={onOpenLyricsPreview}>
            <Sparkles size={16} />
            <span>实时看歌词效果</span>
          </button>
          <button
            type="button"
            className="tp-secondary-pill"
            onClick={() => {
              onResetConfig();
              flashFeedback('已恢复引擎全部默认参数');
            }}
          >
            <RotateCcw size={15} />
            <span>重置默认</span>
          </button>
          <button
            type="button"
            className="tp-secondary-pill"
            onClick={handleExportJson}
            title="导出当前全部引擎参数为 JSON"
          >
            <Download size={15} />
            <span>导出 JSON</span>
          </button>
        </div>

        {(feedbackMsg || dropHint) && (
          <div className="tp-feedback-banner">{feedbackMsg || dropHint}</div>
        )}

        {/* Section 1: Sync & Translation */}
        <section className="tp-section">
          <div className="tp-section-title">同步与翻译</div>
          <div className="tp-card">
            <div className="tp-card-item">
              <AppleSliderRow
                label="歌词时间偏移"
                value={liveStatus.lyricOffsetSec}
                min={-1.5}
                max={1.5}
                step={0.05}
                accentValue
                displayValue={`${liveStatus.lyricOffsetSec >= 0 ? '+' : ''}${liveStatus.lyricOffsetSec.toFixed(2)} s`}
                onChange={(v) => onChangeLyricOffset(Math.round(v * 100) / 100)}
              />
              <div className="tp-chip-row">
                <button
                  type="button"
                  className="tp-pill-btn"
                  onClick={() =>
                    onChangeLyricOffset(Math.max(-1.5, Math.round((liveStatus.lyricOffsetSec - 0.1) * 100) / 100))
                  }
                >
                  -0.10s
                </button>
                <button
                  type="button"
                  className="tp-pill-btn"
                  onClick={() => onChangeLyricOffset(0)}
                >
                  归零
                </button>
                <button
                  type="button"
                  className="tp-pill-btn"
                  onClick={() =>
                    onChangeLyricOffset(Math.min(1.5, Math.round((liveStatus.lyricOffsetSec + 0.1) * 100) / 100))
                  }
                >
                  +0.10s
                </button>
              </div>
            </div>

            <div className="tp-card-divider" />

            <div className="tp-card-item tp-toggle-row">
              <span className="tp-row-label">显示双语歌词翻译</span>
              <button
                type="button"
                className={`tp-ios-switch ${showTranslation ? 'on' : ''}`}
                onClick={onToggleShowTranslation}
                aria-label="显示双语歌词翻译"
              >
                <span className="tp-ios-switch-thumb" />
              </button>
            </div>

            <div className="tp-card-divider" />

            <div className="tp-card-item tp-toggle-row">
              <div>
                <div className="tp-row-label">Apple Music 实时联动 (SMTC)</div>
                <div className="tp-row-sub">
                  {liveStatus.enabled
                    ? liveStatus.hasSession
                      ? `已联动 ${liveStatus.appLabel} · ${liveStatus.lyricSource || '自动搜词中'}`
                      : '联动已开启，等待本机 Apple Music 播放'
                    : '关闭后使用应用内在线曲库或本地音频播放'}
                </div>
              </div>
              <div className="tp-inline-actions">
                {liveStatus.enabled && liveStatus.hasSession && (
                  <button
                    type="button"
                    className="tp-pill-btn"
                    onClick={onRefetchLiveLyrics}
                    title="强制重新匹配当前歌曲歌词"
                  >
                    <RefreshCw size={13} />
                    <span>重搜词</span>
                  </button>
                )}
                <button
                  type="button"
                  className={`tp-ios-switch ${liveStatus.enabled ? 'on' : ''}`}
                  onClick={onToggleLiveSync}
                  aria-label="切换 Apple Music 实时联动"
                >
                  <span className="tp-ios-switch-thumb" />
                </button>
              </div>
            </div>
          </div>
        </section>

        {/* Section 2: Fluid Album Background */}
        <section className="tp-section">
          <div className="tp-section-title">专辑流光背景</div>
          <div className="tp-card">
            <div className="tp-card-item">
              <div className="tp-chip-row">
                {FLUID_VELVET_PRESETS.map((preset) => {
                  const selected = Math.abs(config.scrimStrength - preset.scrimStrength) < 0.025;
                  return (
                    <button
                      key={preset.id}
                      type="button"
                      className={`tp-filter-chip ${selected ? 'active' : ''}`}
                      onClick={() =>
                        onChangeConfig({
                          scrimStrength: preset.scrimStrength,
                          bgSaturation: preset.bgSaturation,
                          bgDepthContrast: preset.bgDepthContrast,
                        })
                      }
                    >
                      {preset.label}
                    </button>
                  );
                })}
              </div>
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="暗化遮罩 (Scrim)"
                value={config.scrimStrength}
                min={0.0}
                max={0.85}
                step={0.01}
                displayValue={config.scrimStrength.toFixed(2)}
                onChange={(v) => onChangeConfig({ scrimStrength: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="背景饱和度"
                value={config.bgSaturation}
                min={0.2}
                max={1.6}
                step={0.02}
                displayValue={config.bgSaturation.toFixed(2)}
                onChange={(v) => onChangeConfig({ bgSaturation: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="深度对比度"
                value={config.bgDepthContrast}
                min={0.5}
                max={1.5}
                step={0.02}
                displayValue={config.bgDepthContrast.toFixed(2)}
                onChange={(v) => onChangeConfig({ bgDepthContrast: v })}
              />
            </div>
          </div>
        </section>

        {/* Section 3: Long Note Detection & Motion Curves */}
        <section className="tp-section">
          <div className="tp-section-title">长音判定与动效曲线</div>
          <div className="tp-card">
            <div className="tp-card-item">
              <div className="tp-row-label" style={{ marginBottom: 10 }}>
                中文长音分组方式
              </div>
              <div className="tp-chip-row">
                {ZH_MODES.map((m) => (
                  <button
                    key={m.value}
                    type="button"
                    className={`tp-filter-chip ${config.zhTriggerMode === m.value ? 'active' : ''}`}
                    onClick={() => onChangeConfig({ zhTriggerMode: m.value })}
                  >
                    {m.label}
                  </button>
                ))}
              </div>
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="中文基础阈值"
                value={config.zhBaseDurationSec}
                min={0.5}
                max={1.8}
                step={0.05}
                displayValue={`${config.zhBaseDurationSec.toFixed(2)} s`}
                onChange={(v) => onChangeConfig({ zhBaseDurationSec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="中文逐字递增"
                value={config.zhStepDurationSec}
                min={0.2}
                max={0.8}
                step={0.05}
                displayValue={`${config.zhStepDurationSec.toFixed(2)} s`}
                onChange={(v) => onChangeConfig({ zhStepDurationSec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="英文单词阈值"
                value={config.enWordDurationSec}
                min={MIN_ENGLISH_LONG_NOTE_DURATION_SEC}
                max={2.0}
                step={0.05}
                displayValue={`${config.enWordDurationSec.toFixed(2)} s`}
                onChange={(v) => onChangeConfig({ enWordDurationSec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="最大强调缩放"
                value={config.longNoteScale}
                min={1.02}
                max={1.24}
                step={0.01}
                displayValue={`${config.longNoteScale.toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ longNoteScale: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="弹簧响应上限"
                value={config.longNoteRiseSec}
                min={1.0}
                max={4.0}
                step={0.05}
                displayValue={`${config.longNoteRiseSec.toFixed(2)} s`}
                onChange={(v) => onChangeConfig({ longNoteRiseSec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="回落余韵倍率"
                value={config.longNoteRecoverySec}
                min={0.5}
                max={2.0}
                step={0.05}
                displayValue={`${config.longNoteRecoverySec.toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ longNoteRecoverySec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="膨胀幅度"
                value={config.longNoteExpansionStrength ?? 1.0}
                min={0.0}
                max={1.5}
                step={0.05}
                displayValue={`${(config.longNoteExpansionStrength ?? 1.0).toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ longNoteExpansionStrength: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="抬起幅度"
                value={config.longNoteLiftStrength ?? 1.0}
                min={0.0}
                max={2.0}
                step={0.05}
                displayValue={`${(config.longNoteLiftStrength ?? 1.0).toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ longNoteLiftStrength: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="推移幅度"
                value={config.longNoteShiftStrength ?? 1.0}
                min={0.0}
                max={1.5}
                step={0.05}
                displayValue={`${(config.longNoteShiftStrength ?? 1.0).toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ longNoteShiftStrength: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="行末高亮淡出"
                value={config.releaseTailSec}
                min={0.3}
                max={2.0}
                step={0.05}
                displayValue={`${config.releaseTailSec.toFixed(2)} s`}
                onChange={(v) => onChangeConfig({ releaseTailSec: v })}
              />
            </div>

            <div className="tp-card-divider" />
            <div className="tp-card-item tp-diag-wrap">{diagnosticSlot}</div>
          </div>
        </section>

        {/* Section 4: Apple 5pt Contour Glow */}
        <section className="tp-section">
          <div className="tp-section-title">轮廓高光 (Apple 5pt Glow)</div>
          <div className="tp-card">
            <div className="tp-card-item">
              <AppleSliderRow
                label="轮廓高光强度"
                value={config.bloomIntensity}
                min={0.0}
                max={2.5}
                step={0.05}
                displayValue={config.bloomIntensity.toFixed(2)}
                onChange={(v) => onChangeConfig({ bloomIntensity: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="聚光宽度 (Glow Sigma)"
                value={config.lensSigma}
                min={0.8}
                max={3.0}
                step={0.05}
                displayValue={`${config.lensSigma.toFixed(2)} 字符`}
                onChange={(v) => onChangeConfig({ lensSigma: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="外光半径"
                value={config.bloomRadius < 1.8 ? config.bloomRadius * 12.5 : config.bloomRadius}
                min={1.5}
                max={12.0}
                step={0.5}
                displayValue={`${(config.bloomRadius < 1.8 ? config.bloomRadius * 12.5 : config.bloomRadius).toFixed(1)} pt`}
                onChange={(v) => onChangeConfig({ bloomRadius: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="唱后退光余韵"
                value={config.unitReleaseSec}
                min={0.25}
                max={3.0}
                step={0.05}
                displayValue={`${config.unitReleaseSec.toFixed(2)}×`}
                onChange={(v) => onChangeConfig({ unitReleaseSec: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="封面色调融合"
                value={config.bloomTintMix}
                min={0.0}
                max={1.0}
                step={0.02}
                displayValue={`${Math.round(config.bloomTintMix * 100)}%`}
                onChange={(v) => onChangeConfig({ bloomTintMix: v })}
              />
            </div>
          </div>
        </section>

        {/* Section 5: Scroll Physics & Depth of Field */}
        <section className="tp-section">
          <div className="tp-section-title">
            滚屏物理与景深 (ζ = {dampingRatio.toFixed(2)})
          </div>
          <div className="tp-card">
            <div className="tp-card-item">
              <AppleSliderRow
                label="弹簧刚度"
                value={config.springStiffness}
                min={60}
                max={360}
                step={5}
                displayValue={String(Math.round(config.springStiffness))}
                onChange={(v) => onChangeConfig({ springStiffness: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="弹簧阻尼"
                value={config.springDamping}
                min={10}
                max={45}
                step={0.5}
                displayValue={config.springDamping.toFixed(1)}
                onChange={(v) => onChangeConfig({ springDamping: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="行级联延迟"
                value={config.lineCascadeDelayMs}
                min={0}
                max={80}
                step={2}
                displayValue={`${Math.round(config.lineCascadeDelayMs)} ms`}
                onChange={(v) => onChangeConfig({ lineCascadeDelayMs: v })}
              />
            </div>
            <div className="tp-card-divider" />
            <div className="tp-card-item">
              <AppleSliderRow
                label="最大景深模糊"
                value={config.maxDofBlurPx}
                min={0}
                max={12}
                step={0.5}
                displayValue={`${config.maxDofBlurPx.toFixed(1)} px`}
                onChange={(v) => onChangeConfig({ maxDofBlurPx: v })}
              />
            </div>
          </div>
        </section>

        {/* Section 6: Local Audio & Lyric Import */}
        <section className="tp-section">
          <div className="tp-section-title">本地音频与歌词导入</div>
          <div className="tp-card">
            {tracks.length > 0 && (
              <>
                <div className="tp-card-item">
                  <div className="tp-track-grid">
                    {tracks.map((tr) => {
                      const isActive = !liveStatus.enabled && activeTrackId === tr.id;
                      return (
                        <button
                          key={tr.id}
                          type="button"
                          className={`tp-track-chip ${isActive ? 'active' : ''}`}
                          onClick={() => {
                            onSelectTrack(tr.id);
                            onOpenLyricsPreview();
                          }}
                        >
                          <img className="tp-track-art" src={tr.coverDataUrl} alt={tr.title} />
                          <div className="tp-track-meta">
                            <div className="tp-track-name">{tr.title}</div>
                            <div className="tp-track-sub">{tr.badge || tr.artist}</div>
                          </div>
                        </button>
                      );
                    })}
                  </div>
                </div>
                <div className="tp-card-divider" />
              </>
            )}
            <div className="tp-card-item tp-toggle-row">
              <div>
                <div className="tp-row-label">导入本地音频 + 逐字歌词测试</div>
                <div className="tp-row-sub">支持 .mp3 / .flac / .m4a 与 .ttml / .yrc / .lrc</div>
              </div>
              <button
                type="button"
                className="tp-pill-btn"
                onClick={() => fileInputRef.current?.click()}
              >
                <Upload size={14} />
                <span>选择文件</span>
              </button>
              <input
                ref={fileInputRef}
                type="file"
                multiple
                accept=".mp3,.m4a,.flac,.wav,.ogg,.ttml,.xml,.yrc,.lrc,audio/*"
                style={{ display: 'none' }}
                onChange={(e) => {
                  if (e.target.files?.length) {
                    onDropFiles(e.target.files);
                    e.target.value = '';
                  }
                }}
              />
            </div>
          </div>
        </section>

        {/* Section 7: Manual Long-Note Glow Marks */}
        <section className="tp-section">
          <div className="tp-section-title">手动长音特效标记</div>
          <div className="tp-card">
            <div className="tp-card-item">
              <div className="tp-toggle-row" style={{ marginBottom: 12 }}>
                <div>
                  <div className="tp-row-label">可视化逐行标记（推荐）</div>
                  <div className="tp-row-sub">
                    当前曲目：{manualGlowTrackKey || '无'}（已标记 {manualGlowMarks.length} 条）
                  </div>
                </div>
                {onOpenManualGlowModal && (
                  <button
                    type="button"
                    className="tp-filter-chip active"
                    onClick={onOpenManualGlowModal}
                  >
                    <Sparkles size={14} />
                    <span>打开逐行标记弹窗</span>
                  </button>
                )}
              </div>
              <div className="tp-manual-form">
                <input
                  type="text"
                  className="tp-input"
                  placeholder="输入要标记的整句歌词（如：微光慢慢靠近）"
                  value={newLineText}
                  onChange={(e) => setNewLineText(e.target.value)}
                />
                <div className="tp-manual-row">
                  <input
                    type="text"
                    className="tp-input"
                    placeholder="片段词（留空则整行发光）"
                    value={newPhraseText}
                    onChange={(e) => setNewPhraseText(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter') handleAddManualMark();
                    }}
                  />
                  <button
                    type="button"
                    className="tp-filter-chip active"
                    onClick={handleAddManualMark}
                    disabled={!newLineText.trim()}
                  >
                    <Plus size={14} />
                    <span>添加</span>
                  </button>
                </div>
              </div>

              {manualGlowMarks.length > 0 && (
                <div className="tp-marks-list">
                  {manualGlowMarks.map((mark) => {
                    const line = manualGlowLines.get(mark.lineKey);
                    return (
                      <div key={`${mark.lineKey}|${mark.phrase}`} className="tp-mark-item">
                        <div>
                          <div className="tp-row-label">{line?.text || mark.lineKey}</div>
                          <div className="tp-row-sub">
                            {mark.phrase ? `片段：${mark.phrase}` : '整行长音发光'}
                          </div>
                        </div>
                        <button
                          type="button"
                          className="tp-danger-icon-btn"
                          onClick={() => onManualGlowMark(mark, false)}
                          title="移除标记"
                        >
                          <Trash2 size={14} />
                        </button>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>
          </div>
        </section>
      </div>
    </div>
  );
};
