import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  CheckCircle2,
  Download,
  Search,
  Sparkles,
  Trash2,
  Upload,
  X,
} from 'lucide-react';
import {
  decodeManualGlowMarks,
  normalizeManualGlowText,
  type ManualGlowLine,
  type ManualGlowMark,
} from '../core/lyrics/manualGlow';

interface ManualGlowModalProps {
  open: boolean;
  trackTitle: string;
  trackKey: string;
  lines: ReadonlyMap<string, ManualGlowLine>;
  marks: readonly ManualGlowMark[];
  allMarksByTrack: Partial<Record<string, ManualGlowMark[]>>;
  onMark: (mark: ManualGlowMark, enabled: boolean) => void;
  onImportMarks: (imported: Partial<Record<string, ManualGlowMark[]>>) => number;
  onClose: () => void;
}

export const ManualGlowModal: React.FC<ManualGlowModalProps> = ({
  open,
  trackTitle,
  trackKey,
  lines,
  marks,
  allMarksByTrack,
  onMark,
  onImportMarks,
  onClose,
}) => {
  const [searchText, setSearchText] = useState('');
  const [selectedLineKey, setSelectedLineKey] = useState<string | null>(null);
  const [phraseInput, setPhraseInput] = useState('');
  const [phraseError, setPhraseError] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<string | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const modalSheetRef = useRef<HTMLDivElement | null>(null);
  const searchInputRef = useRef<HTMLInputElement | null>(null);
  const closeBtnRef = useRef<HTMLButtonElement | null>(null);
  const previousFocusRef = useRef<HTMLElement | null>(null);

  useEffect(() => {
    if (!open) {
      setSelectedLineKey(null);
      setPhraseInput('');
      setPhraseError(null);
      setSearchText('');
      setFeedback(null);
    }
  }, [open, trackKey]);

  // Capture triggering element, focus modal input on open, trap Tab/Shift+Tab, and restore focus on close
  useEffect(() => {
    if (!open) return;
    previousFocusRef.current =
      document.activeElement instanceof HTMLElement ? document.activeElement : null;

    const focusInitial = () => {
      const target = searchInputRef.current || closeBtnRef.current;
      target?.focus?.();
    };
    const rafId = window.requestAnimationFrame(focusInitial);

    const getFocusable = (): HTMLElement[] => {
      const root = modalSheetRef.current;
      if (!root) return [];
      return Array.from(
        root.querySelectorAll<HTMLElement>(
          'button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])'
        )
      ).filter((el) => el.offsetParent !== null || el === document.activeElement || root.contains(el));
    };

    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        onClose();
        return;
      }
      if (e.key === 'Tab') {
        const focusables = getFocusable();
        if (focusables.length === 0) return;
        const first = focusables[0];
        const last = focusables[focusables.length - 1];
        const active = document.activeElement as HTMLElement | null;
        if (e.shiftKey) {
          if (!active || active === first || !modalSheetRef.current?.contains(active)) {
            e.preventDefault();
            last.focus();
          }
        } else {
          if (!active || active === last || !modalSheetRef.current?.contains(active)) {
            e.preventDefault();
            first.focus();
          }
        }
      }
    };
    window.addEventListener('keydown', onKey, true);
    return () => {
      window.cancelAnimationFrame(rafId);
      window.removeEventListener('keydown', onKey, true);
      const prev = previousFocusRef.current;
      previousFocusRef.current = null;
      if (prev && typeof prev.focus === 'function' && prev.isConnected) {
        prev.focus();
      }
    };
  }, [open, onClose]);

  const lineEntries = useMemo(
    () =>
      Array.from(lines.entries()).map(([lineKey, info]) => ({
        lineKey,
        text: info.text,
        count: info.occurrences.length,
      })),
    [lines]
  );

  const filteredLines = useMemo(() => {
    const q = normalizeManualGlowText(searchText).toLowerCase();
    if (!q) return lineEntries;
    return lineEntries.filter(
      (item) =>
        normalizeManualGlowText(item.text).toLowerCase().includes(q) ||
        item.text.toLowerCase().includes(searchText.trim().toLowerCase())
    );
  }, [lineEntries, searchText]);

  const markedLineKeys = useMemo(() => new Set(marks.map((m) => m.lineKey)), [marks]);
  const selectedItem = selectedLineKey ? lineEntries.find((item) => item.lineKey === selectedLineKey) || null : null;

  if (!open) return null;

  const showNotice = (msg: string) => {
    setFeedback(msg);
  };

  const handleApplyMark = () => {
    if (!selectedItem) return;
    const normPhrase = normalizeManualGlowText(phraseInput);
    const normLine = normalizeManualGlowText(selectedItem.text);
    if (normPhrase && !normLine.toLowerCase().includes(normPhrase.toLowerCase())) {
      setPhraseError('这一行没有这段文字，请按歌词内容输入。');
      return;
    }
    onMark({ lineKey: selectedItem.lineKey, phrase: normPhrase }, true);
    showNotice(normPhrase ? `已标记片段「${normPhrase}」长音发光（立即生效）` : '已标记整行长音发光（立即生效）');
    setSelectedLineKey(null);
    setPhraseInput('');
    setPhraseError(null);
  };

  const handleExportJson = () => {
    try {
      const json = JSON.stringify(allMarksByTrack, null, 2);
      const blob = new Blob([json], { type: 'application/json;charset=utf-8' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = 'manual-glow-backup.json';
      document.body.appendChild(a);
      a.click();
      document.body.removeChild(a);
      URL.revokeObjectURL(url);
      showNotice('已导出手动长音标记备份 JSON');
    } catch {
      showNotice('导出失败，请重试');
    }
  };

  const handleImportFile = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = '';
    if (!file) return;
    try {
      const text = await file.text();
      const decoded = decodeManualGlowMarks(JSON.parse(text));
      const added = onImportMarks(decoded);
      showNotice(`已导入 ${added} 条手动长音标记`);
    } catch {
      showNotice('JSON 解析失败，请检查备份文件');
    }
  };

  return (
    <div
      className="mg-modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label="手动长音特效"
      onClick={onClose}
      onPointerDown={(e) => e.stopPropagation()}
      onWheel={(e) => e.stopPropagation()}
    >
      <div ref={modalSheetRef} className="mg-modal-sheet" onClick={(e) => e.stopPropagation()}>
        <header className="mg-modal-header">
          <div className="mg-modal-header-spacer" />
          <h2 className="mg-modal-title">手动长音特效</h2>
          <button
            ref={closeBtnRef}
            type="button"
            className="mg-modal-close-btn"
            onClick={onClose}
            aria-label="关闭手动长音特效"
            title="关闭 (Esc)"
          >
            <X size={16} strokeWidth={2.4} />
          </button>
        </header>

        <div className="mg-modal-body">
          {/* Section 1: Active Marks */}
          <section className="mg-section">
            <div className="mg-section-head">
              <span className="mg-section-title">已生效标记 ({marks.length})</span>
              <span className="mg-section-track" title={trackTitle}>
                {trackTitle}
              </span>
            </div>

            <div className="mg-glass-card">
              {marks.length === 0 ? (
                <div className="mg-empty-copy">
                  当前歌曲还没有手动标记；在下方点选任意歌词行即可一键触发长音辉光与膨胀。
                </div>
              ) : (
                <div className="mg-mark-list">
                  {marks.map((mark) => {
                    const displayLine =
                      lines.get(mark.lineKey)?.text || mark.lineKey.replace(/^text:/, '');
                    return (
                      <div key={`${mark.lineKey}|${mark.phrase}`} className="mg-mark-row">
                        <div className="mg-mark-copy">
                          <div className="mg-mark-line">{displayLine}</div>
                          <div className="mg-mark-sub">
                            {mark.phrase
                              ? `片段发光：${mark.phrase}`
                              : '整行特效（全曲重复句同步生效）'}
                          </div>
                        </div>
                        <button
                          type="button"
                          className="mg-delete-btn"
                          onClick={() => {
                            onMark(mark, false);
                            showNotice('已移除该条手动长音特效');
                          }}
                          aria-label="移除该条手动长音特效"
                          title="移除标记"
                        >
                          <Trash2 size={14} strokeWidth={2.1} />
                        </button>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>
          </section>

          {/* Section 2: Lyric Line Picker */}
          <section className="mg-section">
            <div className="mg-section-head">
              <span className="mg-section-title">选择当前歌曲歌词行（重复句标一次全曲生效）</span>
            </div>

            <div className="mg-glass-card mg-lines-card">
              <div className="mg-search-row">
                <Search size={16} strokeWidth={2} className="mg-search-icon" />
                <input
                  ref={searchInputRef}
                  type="text"
                  className="mg-search-input"
                  placeholder="搜索本曲歌词..."
                  value={searchText}
                  onChange={(e) => setSearchText(e.target.value)}
                />
                {searchText && (
                  <button
                    type="button"
                    className="mg-search-clear"
                    onClick={() => setSearchText('')}
                    aria-label="清空搜索"
                  >
                    <X size={13} strokeWidth={2.4} />
                  </button>
                )}
              </div>

              <div className="mg-lines-list">
                {filteredLines.length === 0 ? (
                  <div className="mg-empty-copy">
                    {lineEntries.length === 0
                      ? '当前歌曲尚未加载歌词，请等待歌词匹配后再标记。'
                      : '没有搜索到匹配的歌词句'}
                  </div>
                ) : (
                  filteredLines.map((item) => {
                    const isSelected = selectedLineKey === item.lineKey;
                    const alreadyMarked = markedLineKeys.has(item.lineKey);
                    return (
                      <button
                        key={item.lineKey}
                        type="button"
                        className={`mg-line-row ${isSelected ? 'selected' : ''}`}
                        onClick={() => {
                          setSelectedLineKey(item.lineKey);
                          setPhraseInput('');
                          setPhraseError(null);
                        }}
                      >
                        <span className="mg-line-text">{item.text}</span>
                        <span className="mg-line-badges">
                          {item.count > 1 && <span className="mg-count-pill">×{item.count}</span>}
                          {alreadyMarked && (
                            <Sparkles size={14} strokeWidth={2.1} className="mg-marked-icon" />
                          )}
                        </span>
                      </button>
                    );
                  })
                )}
              </div>
            </div>
          </section>

          {/* Section 3: Cross-platform JSON Backup */}
          <section className="mg-section">
            <div className="mg-section-head">
              <span className="mg-section-title">手动特效备份 (Win / Mac / iOS 互通)</span>
            </div>
            <div className="mg-backup-actions">
              <button
                type="button"
                className="mg-backup-btn"
                onClick={() => fileInputRef.current?.click()}
              >
                <Download size={14} strokeWidth={2.1} />
                <span>导入 JSON</span>
              </button>
              <button type="button" className="mg-backup-btn" onClick={handleExportJson}>
                <Upload size={14} strokeWidth={2.1} />
                <span>导出 JSON</span>
              </button>
              <input
                ref={fileInputRef}
                type="file"
                accept=".json,application/json"
                style={{ display: 'none' }}
                onChange={(e) => void handleImportFile(e)}
              />
            </div>

            {feedback && (
              <div className="mg-feedback-row">
                <CheckCircle2 size={14} strokeWidth={2.2} />
                <span>{feedback}</span>
              </div>
            )}
          </section>
        </div>

        {/* Sticky Bottom Selected-Line Action Bar (1:1 iOS ManualGlowEditorSheet.swift) */}
        {selectedItem && (
          <div className="mg-action-bar">
            <div className="mg-action-top">
              <div className="mg-action-copy">
                <span className="mg-action-label">已选歌词</span>
                <span className="mg-action-line">{selectedItem.text}</span>
              </div>
              <button
                type="button"
                className="mg-action-dismiss"
                onClick={() => {
                  setSelectedLineKey(null);
                  setPhraseInput('');
                  setPhraseError(null);
                }}
                aria-label="取消选中"
              >
                <X size={15} strokeWidth={2.3} />
              </button>
            </div>

            <input
              type="text"
              className="mg-phrase-input"
              placeholder="指定发光片段（留空则整行发光）"
              value={phraseInput}
              onChange={(e) => {
                setPhraseInput(e.target.value);
                setPhraseError(null);
              }}
              onKeyDown={(e) => {
                if (e.key === 'Enter') {
                  e.preventDefault();
                  handleApplyMark();
                }
              }}
            />

            {phraseError && <div className="mg-phrase-error">{phraseError}</div>}

            <button type="button" className="mg-apply-btn" onClick={handleApplyMark}>
              <Sparkles size={15} strokeWidth={2.2} />
              <span>{phraseInput.trim() ? '标记该片段发光' : '标记整行发光'}</span>
            </button>
          </div>
        )}
      </div>
    </div>
  );
};
