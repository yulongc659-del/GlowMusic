import React, { useId, useRef, useState } from 'react';
import { Check, ChevronDown, Columns2, Download, Radio, RefreshCw, RotateCcw, Search, Upload } from 'lucide-react';
import {
  buildSwiftMigrationExport,
  FLUID_VELVET_PRESETS,
  LONG_NOTE_CHARACTER_LIMITS,
  LONG_NOTE_MOTION,
  MIN_ENGLISH_LONG_NOTE_DURATION_SEC,
  type EngineConfig,
  type ZhTriggerMode,
} from '../core/config';
import type { UnitDiagnostic } from '../core/engine/longNote';
import type { LiveSyncStatus } from '../core/liveSync';
import { normalizeManualGlowText, type ManualGlowLine, type ManualGlowMark } from '../core/lyrics/manualGlow';
import type { LyricTrack } from '../core/lyrics/types';

interface ControlLabProps {
  config: EngineConfig;
  manualGlowTrackKey: string;
  manualGlowLines: ReadonlyMap<string, ManualGlowLine>;
  manualGlowMarks: readonly ManualGlowMark[];
  onManualGlowMark: (mark: ManualGlowMark, enabled: boolean) => void;
  tracks: LyricTrack[];
  activeTrackId: string;
  liveStatus: LiveSyncStatus;
  onToggleLiveSync: () => void;
  onChangeLyricOffset: (offsetSec: number) => void;
  onRefetchLiveLyrics: () => void;
  onChangeConfig: (patch: Partial<EngineConfig>) => void;
  onResetConfig: () => void;
  onSelectTrack: (trackId: string) => void;
  onDropFiles: (files: FileList) => void;
  onEnterDualPane: () => void;
  dropHint: string | null;
  diagnosticSlot: React.ReactNode;
}

interface SliderControlProps {
  label: string;
  value: number;
  min: number;
  max: number;
  step: number;
  displayValue: string;
  onChange: (val: number) => void;
}

const SliderControl: React.FC<SliderControlProps> = ({
  label,
  value,
  min,
  max,
  step,
  displayValue,
  onChange,
}) => (
  <div className="slider-row">
    <div className="slider-meta">
      <span className="slider-label">{label}</span>
      <span className="slider-value">{displayValue}</span>
    </div>
    <input
      type="range"
      aria-label={label}
      className="studio-range"
      min={min}
      max={max}
      step={step}
      value={value}
      onChange={(e) => onChange(parseFloat(e.target.value))}
    />
  </div>
);

const ZH_MODES: { value: ZhTriggerMode; label: string }[] = [
  { value: 'unit', label: '整段连续' },
  { value: 'phrase', label: '语义词块' },
  { value: 'char', label: '单字独立' },
];

export const DiagnosticReadout: React.FC<{ diagnostics: UnitDiagnostic[] }> = React.memo(
  ({ diagnostics }) => (
    <div className="diag-strip">
      <div className="diag-strip-header">
        <span>当前活跃行判定读数</span>
        <span>字数 · 实测 / 阈值</span>
      </div>
      {diagnostics.length === 0 ? (
        <div className="diag-empty">等待歌词行进入活跃区…</div>
      ) : (
        <div className="diag-chips">
          {diagnostics.map((d) => (
            <div key={d.unitId} className={`diag-chip ${d.triggered ? 'triggered' : 'muted'}`}>
              <span className="diag-chip-text" title={d.text}>
                {d.text}
              </span>
              <span className="diag-chip-meta">
                {d.charCount}{d.lang === 'en' ? '字母' : '字'} · {d.actualDuration.toFixed(2)}s /{' '}
                {d.requiredThreshold.toFixed(2)}s
              </span>
              <span
                className={`diag-badge ${d.triggered ? 'on' : 'off'}`}
                title={d.blockedByPhraseLength
                  ? `这段歌词超过 ${LONG_NOTE_CHARACTER_LIMITS[d.lang]} ${d.lang === 'en' ? '字母' : '字'}`
                  : undefined}
              >
                {d.blockedByPhraseLength ? '超长' : d.triggered ? '触发' : '静默'}
              </span>
            </div>
          ))}
        </div>
      )}
    </div>
  )
);

DiagnosticReadout.displayName = 'DiagnosticReadout';

function ManualGlowControl({ lines, marks, onChange }: {
  lines: ReadonlyMap<string, ManualGlowLine>;
  marks: readonly ManualGlowMark[];
  onChange: (mark: ManualGlowMark, enabled: boolean) => void;
}) {
  const [lineKey, setLineKey] = useState('');
  const [pickerOpen, setPickerOpen] = useState(false);
  const [query, setQuery] = useState('');
  const [phrase, setPhrase] = useState('');
  const [error, setError] = useState('');
  const pickerId = useId();
  const pickerButtonRef = useRef<HTMLButtonElement>(null);
  const resultsRef = useRef<HTMLUListElement>(null);
  const selected = lines.get(lineKey);
  const searchText = normalizeManualGlowText(query).toLowerCase();
  const results = pickerOpen ? [...lines].filter(([, { text }]) =>
    normalizeManualGlowText(text).toLowerCase().includes(searchText)) : [];

  const closePicker = () => {
    setPickerOpen(false);
    pickerButtonRef.current?.focus();
  };

  const pickLine = (key: string) => {
    setLineKey(key);
    setPhrase('');
    setError('');
    closePicker();
  };

  return (
    <section className="lab-section">
      <div className="lab-section-title">手动长音特效</div>
      <form className="manual-glow-form" onSubmit={(event) => {
        event.preventDefault();
        if (!selected) return;
        const text = normalizeManualGlowText(phrase);
        if (text && !normalizeManualGlowText(selected.text).includes(text)) {
          setError('这一行没有这段文字，请按歌词原文输入。');
          return;
        }
        onChange({ lineKey, phrase: text }, true);
        setPhrase('');
        setError('');
      }}>
        <div
          className="manual-glow-picker"
          onKeyDown={(event) => {
            if (event.key === 'Escape' && pickerOpen) {
              event.preventDefault();
              event.stopPropagation();
              closePicker();
            }
          }}
        >
          <button
            type="button"
            className="manual-glow-picker-trigger"
            ref={pickerButtonRef}
            aria-expanded={pickerOpen}
            aria-controls={pickerOpen ? pickerId : undefined}
            title={selected?.text}
            disabled={lines.size === 0}
            onClick={() => {
              setQuery('');
              setPickerOpen((open) => !open);
            }}
          >
            <span>{selected?.text ?? (lines.size ? '选一行歌词' : '当前曲目暂无歌词')}</span>
            {selected && selected.occurrences.length > 1 &&
              <span className="manual-glow-repeat">{selected.occurrences.length} 次</span>}
            <ChevronDown size={13} className="manual-glow-chevron" aria-hidden="true" />
          </button>
          {pickerOpen && (
            <div id={pickerId} className="manual-glow-picker-panel">
              <div className="manual-glow-search">
                <Search size={14} aria-hidden="true" />
                <input
                  type="search"
                  aria-label="搜索歌词"
                  placeholder="搜索歌词"
                  autoFocus
                  value={query}
                  onChange={(event) => setQuery(event.target.value)}
                  onKeyDown={(event) => {
                    if (event.nativeEvent.isComposing) return;
                    if (event.key === 'Enter') {
                      event.preventDefault();
                      if (results[0]) pickLine(results[0][0]);
                    } else if (event.key === 'ArrowDown') {
                      event.preventDefault();
                      resultsRef.current?.querySelector('button')?.focus();
                    }
                  }}
                />
              </div>
              <ul ref={resultsRef} className="manual-glow-results" aria-label="歌词搜索结果">
                {results.map(([key, { text, occurrences }]) => (
                  <li key={key}>
                    <button
                      type="button"
                      aria-pressed={key === lineKey}
                      title={`第 ${occurrences.map(({ index }) => index + 1).join('、')} 行`}
                      onClick={() => pickLine(key)}
                    >
                      <span>{text}</span>
                      {occurrences.length > 1 && <span className="manual-glow-repeat">{occurrences.length} 次</span>}
                    </button>
                  </li>
                ))}
              </ul>
              {results.length === 0 && <div className="manual-glow-empty" role="status">没有找到歌词</div>}
            </div>
          )}
        </div>
        <div className="manual-glow-entry">
          <input
            type="text"
            aria-label="指定字词"
            placeholder="输入字词，留空则标记整行"
            value={phrase}
            disabled={!selected}
            onChange={(event) => {
              setPhrase(event.target.value);
              setError('');
            }}
          />
          <button type="submit" className="live-mini-btn" disabled={!selected}>添加</button>
        </div>
        {error && <div className="manual-glow-error" role="status">{error}</div>}
      </form>
      {marks.length > 0 && (
        <ul className="manual-glow-marks" aria-label="已标记歌词">
          {marks.map((mark) => {
            const line = lines.get(mark.lineKey);
            const text = mark.phrase || line?.text || '当前歌词版本中未找到该行';
            return (
              <li key={JSON.stringify([mark.lineKey, mark.phrase])}>
                <span title={line?.text}>{text}</span>
                {line && line.occurrences.length > 1 &&
                  <span className="manual-glow-repeat">{line.occurrences.length} 次</span>}
                <button type="button" className="live-mini-btn" onClick={() => onChange(mark, false)}>
                  移除
                </button>
              </li>
            );
          })}
        </ul>
      )}
    </section>
  );
}

export const ControlLab: React.FC<ControlLabProps> = React.memo(
  ({
    config,
    manualGlowTrackKey,
    manualGlowLines,
    manualGlowMarks,
    onManualGlowMark,
    tracks,
    activeTrackId,
    liveStatus,
    onToggleLiveSync,
    onChangeLyricOffset,
    onRefetchLiveLyrics,
    onChangeConfig,
    onResetConfig,
    onSelectTrack,
    onDropFiles,
    onEnterDualPane,
    dropHint,
    diagnosticSlot,
  }) => {
    const fileInputRef = useRef<HTMLInputElement | null>(null);
    const [dragOver, setDragOver] = useState(false);
    const [exported, setExported] = useState(false);

    const handleExportJson = () => {
      const payload = buildSwiftMigrationExport(config);
      const json = JSON.stringify(payload, null, 2);

      const blob = new Blob([json], { type: 'application/json;charset=utf-8' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = `apple-music-lyric-engine-v2-params.json`;
      a.click();
      URL.revokeObjectURL(url);

      void navigator.clipboard?.writeText(json).catch(() => undefined);

      setExported(true);
      window.setTimeout(() => setExported(false), 2000);
    };

    const zeta = (config.springDamping / (2 * Math.sqrt(Math.max(1, config.springStiffness)))).toFixed(2);

    return (
      <aside className="lab-panel">
        <div className="lab-header">
          <div>
            <div className="lab-brand-title">歌词引擎调参实验室</div>
            <div className="lab-brand-sub">WebGL2 GPU Glyph Atlas · SwiftUI / Metal 原型</div>
          </div>
          <button
            type="button"
            className="live-mini-btn"
            onClick={onEnterDualPane}
            title="进入桌面横屏双栏沉浸播放器 (快捷键 F)"
          >
            <Columns2 size={12} />
            <span>双栏</span>
          </button>
        </div>

        <div className="lab-scroll-body">
          {/* Live Windows SMTC + Auto Multi-Source Lyrics Card */}
          <section className="lab-section">
            <div className={`live-sync-card ${liveStatus.enabled ? 'active' : ''}`}>
              <div className="live-sync-top">
                <div className="live-sync-title-wrap">
                  <span
                    className={`live-dot ${
                      liveStatus.enabled
                        ? liveStatus.bridgeOnline && liveStatus.hasSession
                          ? 'online'
                          : 'waiting'
                        : ''
                    }`}
                  />
                  <div>
                    <div className="live-sync-title">Apple Music 实时联动</div>
                    <div className="live-sync-sub">
                      {!liveStatus.enabled
                        ? '联动本机官方客户端 · 自动搜逐字歌词'
                        : !liveStatus.bridgeOnline
                          ? '正在连接本地 SMTC 桥接服务…'
                          : liveStatus.hasSession
                            ? `已接管 ${liveStatus.appLabel} · 双向播控`
                            : '请打开 Windows Apple Music 播放任意歌曲'}
                    </div>
                  </div>
                </div>

                <button
                  type="button"
                  className={`live-toggle-btn ${liveStatus.enabled ? 'on' : ''}`}
                  onClick={onToggleLiveSync}
                >
                  <Radio size={12} />
                  <span>{liveStatus.enabled ? '联动中' : '开启'}</span>
                </button>
              </div>

              {liveStatus.enabled && (
                <div className="live-sync-details">
                  <div className="live-source-row">
                    <span className="live-source-badge">
                      {liveStatus.lyricStatus === 'loading'
                        ? '正在联网匹配逐字歌词…'
                        : liveStatus.lyricStatus === 'matched'
                          ? `${liveStatus.lyricSource}`
                          : liveStatus.lyricStatus === 'not_found'
                            ? '未匹配到在线歌词（可拖入本地文件）'
                            : '等待曲目切入…'}
                    </span>
                    {liveStatus.hasSession && (
                      <button
                        type="button"
                        className="live-mini-btn"
                        onClick={onRefetchLiveLyrics}
                        title="绕过缓存重新在线搜词"
                      >
                        <RefreshCw size={11} />
                        <span>重搜</span>
                      </button>
                    )}
                  </div>

                  <SliderControl
                    label="歌词时轴微调 (+提前 / -延后)"
                    value={liveStatus.lyricOffsetSec}
                    min={-3.0}
                    max={3.0}
                    step={0.05}
                    displayValue={`${liveStatus.lyricOffsetSec >= 0 ? '+' : ''}${liveStatus.lyricOffsetSec.toFixed(2)} s`}
                    onChange={onChangeLyricOffset}
                  />
                </div>
              )}
            </div>
          </section>

          {/* Pinned 2x2 Track Switcher */}
          <section className="lab-section">
            <div className="lab-section-title">
              <span>边界测试曲库</span>
              <span>点击即切</span>
            </div>

            <div className="track-list">
              {tracks.map((t) => (
                <button
                  key={t.id}
                  type="button"
                  className={`track-card ${t.id === activeTrackId ? 'active' : ''}`}
                  onClick={() => onSelectTrack(t.id)}
                  title={t.description}
                >
                  <img className="track-card-thumb" src={t.coverDataUrl} alt={t.title} />
                  <div className="track-card-body">
                    <div className="track-card-top">
                      <span className="track-card-title">{t.title}</span>
                    </div>
                    <div className="track-card-desc">{t.badge}</div>
                  </div>
                </button>
              ))}
            </div>
          </section>

          {/* Section 1: Language-Aware Dynamic Long-Note Thresholds */}
          <section className="lab-section">
            <div className="lab-section-title">
              <span>语言感知动态长音引擎</span>
              <span>空格分段 · 中文 {LONG_NOTE_CHARACTER_LIMITS.zh} 字 / 英文 {LONG_NOTE_CHARACTER_LIMITS.en} 字母上限</span>
            </div>

            <div className="segmented-control" role="tablist" aria-label="中文分词触发模式">
              {ZH_MODES.map((m) => (
                <button
                  key={m.value}
                  type="button"
                  className={`segmented-btn ${config.zhTriggerMode === m.value ? 'active' : ''}`}
                  onClick={() => onChangeConfig({ zhTriggerMode: m.value })}
                >
                  {m.label}
                </button>
              ))}
            </div>

            <div className="formula-hint">
              中文阈值 T(N) = {config.zhBaseDurationSec.toFixed(2)} + (N−1)×
              {config.zhStepDurationSec.toFixed(2)}s · 4字需{' '}
              {(config.zhBaseDurationSec + 3 * config.zhStepDurationSec).toFixed(2)}s
            </div>

            <SliderControl
              label="中文单字基础时长 (T_base)"
              value={config.zhBaseDurationSec}
              min={0.5}
              max={1.8}
              step={0.05}
              displayValue={`${config.zhBaseDurationSec.toFixed(2)} s`}
              onChange={(v) => onChangeConfig({ zhBaseDurationSec: v })}
            />
            <SliderControl
              label="中文每增一字递增 (T_step)"
              value={config.zhStepDurationSec}
              min={0.2}
              max={0.8}
              step={0.05}
              displayValue={`+${config.zhStepDurationSec.toFixed(2)} s/字`}
              onChange={(v) => onChangeConfig({ zhStepDurationSec: v })}
            />
            <SliderControl
              label="英文单词触发时长 (T_word)"
              value={config.enWordDurationSec}
              min={MIN_ENGLISH_LONG_NOTE_DURATION_SEC}
              max={2.0}
              step={0.05}
              displayValue={`${config.enWordDurationSec.toFixed(2)} s`}
              onChange={(v) => onChangeConfig({ enWordDurationSec: v })}
            />
            <SliderControl
              label="长音峰值缩放"
              value={config.longNoteScale}
              min={1.04}
              max={1.24}
              step={0.005}
              displayValue={`${config.longNoteScale.toFixed(3)}×`}
              onChange={(v) => onChangeConfig({ longNoteScale: v })}
            />
            <SliderControl
              label="长音弹簧响应上限"
              value={config.longNoteRiseSec}
              min={0.5}
              max={5.0}
              step={0.1}
              displayValue={`${config.longNoteRiseSec.toFixed(1)} s`}
              onChange={(v) => onChangeConfig({ longNoteRiseSec: v })}
            />
            <SliderControl
              label="长音回落余韵倍率"
              value={config.longNoteRecoverySec}
              min={0.25}
              max={3.0}
              step={0.05}
              displayValue={`${config.longNoteRecoverySec.toFixed(2)}×`}
              onChange={(v) => onChangeConfig({ longNoteRecoverySec: v })}
            />
            <SliderControl
              label="行末高亮淡出时长 (Release Tail)"
              value={config.releaseTailSec}
              min={0.3}
              max={3.0}
              step={0.05}
              displayValue={`${config.releaseTailSec.toFixed(2)} s`}
              onChange={(v) => onChangeConfig({ releaseTailSec: v })}
            />
          </section>

          {/* Section 2: Optical Bloom */}
          <section className="lab-section">
            <div className="lab-section-title">
              <span>光学外发光 · 同上下文 FBO</span>
              <span>Zero Copy</span>
            </div>

            <SliderControl
              label="发光强度 (Bloom Intensity)"
              value={config.bloomIntensity}
              min={0}
              max={2.5}
              step={0.05}
              displayValue={config.bloomIntensity.toFixed(2)}
              onChange={(v) => onChangeConfig({ bloomIntensity: v })}
            />
            <SliderControl
              label="聚光宽度 (Glow Sigma)"
              value={config.lensSigma}
              min={0.8}
              max={3}
              step={0.05}
              displayValue={`${config.lensSigma.toFixed(2)} 字`}
              onChange={(v) => onChangeConfig({ lensSigma: v })}
            />
            <SliderControl
              label="唱后退光余韵倍率"
              value={config.unitReleaseSec}
              min={0.25}
              max={3.0}
              step={0.05}
              displayValue={`${config.unitReleaseSec.toFixed(2)}×`}
              onChange={(v) => onChangeConfig({ unitReleaseSec: v })}
            />
            <SliderControl
              label="轮廓外光半径 (Radius)"
              value={config.bloomRadius < 1.8 ? config.bloomRadius * 12.5 : config.bloomRadius}
              min={1.5}
              max={12.0}
              step={0.5}
              displayValue={`${(config.bloomRadius < 1.8 ? config.bloomRadius * 12.5 : config.bloomRadius).toFixed(1)} pt`}
              onChange={(v) => onChangeConfig({ bloomRadius: v })}
            />
            <SliderControl
              label="封面高光色调融合"
              value={config.bloomTintMix}
              min={0}
              max={1}
              step={0.02}
              displayValue={`${Math.round(config.bloomTintMix * 100)}%`}
              onChange={(v) => onChangeConfig({ bloomTintMix: v })}
            />
          </section>

          <ManualGlowControl
            key={manualGlowTrackKey}
            lines={manualGlowLines}
            marks={manualGlowMarks}
            onChange={onManualGlowMark}
          />

          {/* Section 3: Cascade Spring Scroll & DOF */}
          <section className="lab-section">
            <div className="lab-section-title">
              <span>临界阻尼滚屏 & GPU 景深</span>
              <span>ζ = {zeta}</span>
            </div>

            <SliderControl
              label="弹簧刚度 (Stiffness)"
              value={config.springStiffness}
              min={60}
              max={360}
              step={5}
              displayValue={`${Math.round(config.springStiffness)}`}
              onChange={(v) => onChangeConfig({ springStiffness: v })}
            />
            <SliderControl
              label="弹簧阻尼 (Damping)"
              value={config.springDamping}
              min={10}
              max={45}
              step={0.2}
              displayValue={config.springDamping.toFixed(1)}
              onChange={(v) => onChangeConfig({ springDamping: v })}
            />
            <SliderControl
              label="行级联波浪延迟"
              value={config.lineCascadeDelayMs}
              min={0}
              max={50}
              step={1}
              displayValue={`${Math.round(config.lineCascadeDelayMs)} ms`}
              onChange={(v) => onChangeConfig({ lineCascadeDelayMs: v })}
            />
            <SliderControl
              label="景深最大模糊度"
              value={config.maxDofBlurPx}
              min={0}
              max={12}
              step={0.25}
              displayValue={`${config.maxDofBlurPx.toFixed(1)} px`}
              onChange={(v) => onChangeConfig({ maxDofBlurPx: v })}
            />
          </section>

          {/* Section 4: Dark-Velvet Fluid Background Grading */}
          <section className="lab-section">
            <div className="lab-section-title">
              <span>流光暗丝绒背景 · Fluid Velvet</span>
              <span>实时调色</span>
            </div>

            <div className="segmented-control" role="group" aria-label="流光背景预设">
              {FLUID_VELVET_PRESETS.map((preset) => {
                const isActive =
                  Math.abs(config.scrimStrength - preset.scrimStrength) < 0.025 &&
                  Math.abs(config.bgSaturation - preset.bgSaturation) < 0.04 &&
                  Math.abs(config.bgDepthContrast - preset.bgDepthContrast) < 0.04;
                return (
                  <button
                    key={preset.id}
                    type="button"
                    className={`seg-btn ${isActive ? 'active' : ''}`}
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

            <SliderControl
              label="背景暗度压制 (Darkness)"
              value={config.scrimStrength}
              min={0}
              max={0.85}
              step={0.02}
              displayValue={`${Math.round(config.scrimStrength * 100)}%`}
              onChange={(v) => onChangeConfig({ scrimStrength: v })}
            />
            <SliderControl
              label="背景色彩浓度 (Saturation)"
              value={config.bgSaturation}
              min={0.2}
              max={1.6}
              step={0.02}
              displayValue={`${Math.round(config.bgSaturation * 100)}%`}
              onChange={(v) => onChangeConfig({ bgSaturation: v })}
            />
            <SliderControl
              label="流光明暗层次 (Velvet Depth)"
              value={config.bgDepthContrast}
              min={0.5}
              max={1.5}
              step={0.02}
              displayValue={`${Math.round(config.bgDepthContrast * 100)}%`}
              onChange={(v) => onChangeConfig({ bgDepthContrast: v })}
            />
          </section>
        </div>

        {/* Bottom Dock: Live Diagnostic Readout + Local Dropzone + Export JSON */}
        <div className="lab-footer">
          {diagnosticSlot}

          <div
            className={`dropzone-box ${dragOver ? 'drag-over' : ''}`}
            onClick={() => fileInputRef.current?.click()}
            onDragOver={(e) => {
              e.preventDefault();
              setDragOver(true);
            }}
            onDragLeave={() => setDragOver(false)}
            onDrop={(e) => {
              e.preventDefault();
              setDragOver(false);
              if (e.dataTransfer.files?.length) {
                onDropFiles(e.dataTransfer.files);
              }
            }}
          >
            <div style={{ minWidth: 0 }}>
              <div style={{ fontSize: 12, fontWeight: 600, color: 'rgba(255,255,255,0.9)' }}>
                {dropHint || '拖入本地音频 + 逐字歌词测试'}
              </div>
              <div style={{ fontSize: 11, color: 'rgba(255,255,255,0.48)', marginTop: 2 }}>
                .mp3 / .m4a / .flac · .ttml / .yrc / .lrc
              </div>
            </div>
            <Upload size={16} color="rgba(255,255,255,0.68)" style={{ flexShrink: 0 }} />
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

          <div className="lab-action-row">
            <button type="button" className="lab-primary-btn" onClick={handleExportJson}>
              {exported ? <Check size={15} /> : <Download size={15} />}
              <span>{exported ? '已导出并复制 JSON' : '导出参数 JSON'}</span>
            </button>

            <button
              type="button"
              className="lab-ghost-btn"
              onClick={onResetConfig}
              title="恢复默认参数"
            >
              <RotateCcw size={14} />
              <span>重置</span>
            </button>
          </div>
        </div>
      </aside>
    );
  }
);

ControlLab.displayName = 'ControlLab';
