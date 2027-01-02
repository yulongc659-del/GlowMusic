import React, { useState } from 'react';
import {
  GripVertical,
  ListMusic,
  Music2,
  Play,
  Repeat,
  Repeat1,
  Shuffle,
  Trash2,
  X,
} from 'lucide-react';
import type { LiveSyncStatus, RepeatMode } from '../core/liveSync';
import type { LyricTrack } from '../core/lyrics/types';
import {
  getArtworkProxyUrl,
  type CatalogTrack,
  type LibraryTrackItem,
} from '../core/musicPlatformApi';

interface QueueDrawerProps {
  open: boolean;
  displayedTrack: LyricTrack;
  isPlaying: boolean;
  liveStatus: LiveSyncStatus;
  queue: CatalogTrack[];
  activeCatalogId: string;
  activeQueueEntryId?: string;
  recentTracks: LibraryTrackItem[];
  shuffleEnabled: boolean;
  repeatMode: RepeatMode;
  onClose: () => void;
  onToggleShuffle: () => void;
  onCycleRepeat: () => void;
  onPlayQueueTrack: (track: CatalogTrack) => void;
  onRemoveQueueTrack: (trackId: string) => void;
  onReorderQueue?: (fromUpNextIndex: number, toUpNextIndex: number) => void;
  onClearQueue: () => void;
  onPlayLibraryItem: (item: LibraryTrackItem) => void;
}

function fmtDur(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return '--:--';
  const m = Math.floor(s / 60);
  const r = s % 60;
  return `${m}:${String(r).padStart(2, '0')}`;
}

export const QueueDrawer: React.FC<QueueDrawerProps> = React.memo(
  ({
    open,
    displayedTrack,
    isPlaying,
    liveStatus,
    queue,
    activeCatalogId,
    activeQueueEntryId = '',
    recentTracks,
    shuffleEnabled,
    repeatMode,
    onClose,
    onToggleShuffle,
    onCycleRepeat,
    onPlayQueueTrack,
    onRemoveQueueTrack,
    onReorderQueue,
    onClearQueue,
    onPlayLibraryItem,
  }) => {
    const [dragIndex, setDragIndex] = useState<number | null>(null);
    const [dragOverIndex, setDragOverIndex] = useState<number | null>(null);

    if (!open) return null;

    const currentIdx = activeQueueEntryId
      ? queue.findIndex((t) => t.queueEntryId === activeQueueEntryId)
      : -1;
    const resolvedIdx = currentIdx >= 0 ? currentIdx : queue.findIndex((t) => t.id === activeCatalogId);
    const upNext =
      resolvedIdx >= 0
        ? [...queue.slice(resolvedIdx + 1), ...queue.slice(0, resolvedIdx)]
        : queue;

    return (
      <div className="queue-drawer-backdrop" onClick={onClose}>
        <aside className="queue-drawer-panel" onClick={(e) => e.stopPropagation()}>
          <div className="queue-drawer-header">
            <div className="queue-drawer-title-wrap">
              <ListMusic size={17} />
              <div>
                <div className="queue-drawer-title">待播列表</div>
                <div className="queue-drawer-sub">
                  {liveStatus.enabled
                    ? `Apple Music 联动模式 · ${liveStatus.appLabel}`
                    : queue.length > 0
                      ? `队列共 ${queue.length} 首歌曲`
                      : '当前队列为空'}
                </div>
              </div>
            </div>

            <button
              type="button"
              className="queue-drawer-close"
              onClick={onClose}
              title="关闭待播列表 (Esc)"
              aria-label="关闭待播列表"
            >
              <X size={16} />
            </button>
          </div>

          {/* Mode Controls Strip */}
          <div className="queue-mode-bar">
            <button
              type="button"
              className={`queue-mode-chip ${shuffleEnabled ? 'active' : ''}`}
              onClick={onToggleShuffle}
            >
              <Shuffle size={13} />
              <span>{shuffleEnabled ? '随机播放中' : '随机播放'}</span>
            </button>

            <button
              type="button"
              className={`queue-mode-chip ${repeatMode !== 'off' ? 'active' : ''}`}
              onClick={onCycleRepeat}
            >
              {repeatMode === 'one' ? <Repeat1 size={13} /> : <Repeat size={13} />}
              <span>
                {repeatMode === 'one'
                  ? '单曲循环'
                  : repeatMode === 'all'
                    ? '列表循环'
                    : '顺序播放'}
              </span>
            </button>

            {queue.length > 0 && !liveStatus.enabled && (
              <button
                type="button"
                className="queue-clear-btn"
                onClick={onClearQueue}
                title="清空待播队列"
              >
                <Trash2 size={13} />
                <span>清空</span>
              </button>
            )}
          </div>

          <div className="queue-drawer-scroll">
            {/* Currently Playing Card */}
            <div className="queue-section-label">正在播放</div>
            <div className="queue-now-card">
              <img
                className="queue-now-cover"
                src={displayedTrack.coverDataUrl}
                alt={displayedTrack.title}
              />
              <div className="queue-now-meta">
                <div className="queue-now-title">{displayedTrack.title}</div>
                <div className="queue-now-artist">{displayedTrack.artist}</div>
              </div>
              <span className={`queue-now-status ${isPlaying ? 'playing' : ''}`}>
                {isPlaying ? '播放中' : '已暂停'}
              </span>
            </div>

            {/* Up Next Queue List (Supports Drag-to-Reorder) */}
            {!liveStatus.enabled && upNext.length > 0 ? (
              <>
                <div className="queue-section-label">接下来播放 ({upNext.length}) · 可拖拽排序</div>
                <div className="queue-list">
                  {upNext.map((tr, i) => {
                    const art = getArtworkProxyUrl(tr.artworkUrl);
                    const isDragging = dragIndex === i;
                    const isDragOver = dragOverIndex === i && dragIndex !== null && dragIndex !== i;
                    return (
                      <div
                        key={tr.queueEntryId || `${tr.id}-${i}`}
                        className={`queue-item-row ${isDragging ? 'is-dragging' : ''} ${isDragOver ? 'is-drag-over' : ''}`}
                        draggable={Boolean(onReorderQueue)}
                        onDragStart={(e) => {
                          setDragIndex(i);
                          setDragOverIndex(i);
                          e.dataTransfer.effectAllowed = 'move';
                          try {
                            e.dataTransfer.setData('text/plain', String(i));
                          } catch {}
                        }}
                        onDragOver={(e) => {
                          if (dragIndex === null) return;
                          e.preventDefault();
                          e.dataTransfer.dropEffect = 'move';
                          if (dragOverIndex !== i) setDragOverIndex(i);
                        }}
                        onDrop={(e) => {
                          e.preventDefault();
                          if (dragIndex !== null && dragIndex !== i) {
                            onReorderQueue?.(dragIndex, i);
                          }
                          setDragIndex(null);
                          setDragOverIndex(null);
                        }}
                        onDragEnd={() => {
                          setDragIndex(null);
                          setDragOverIndex(null);
                        }}
                        onClick={() => onPlayQueueTrack(tr)}
                      >
                        {onReorderQueue && (
                          <span
                            className="queue-drag-handle"
                            title="按住拖动调整顺序"
                            onClick={(e) => e.stopPropagation()}
                          >
                            <GripVertical size={14} />
                          </span>
                        )}
                        <div className="queue-item-thumb-wrap">
                          {art ? (
                            <img className="queue-item-thumb" src={art} alt={tr.title} loading="lazy" />
                          ) : (
                            <div className="queue-item-thumb placeholder">
                              <Music2 size={14} />
                            </div>
                          )}
                          <span className="queue-item-play-overlay">
                            <Play size={12} fill="currentColor" />
                          </span>
                        </div>
                        <div className="queue-item-meta">
                          <div className="queue-item-title">{tr.title}</div>
                          <div className="queue-item-artist">
                            {tr.artist}
                            {tr.album ? ` · ${tr.album}` : ''}
                          </div>
                        </div>
                        <span className="queue-item-dur">{fmtDur(tr.durationSec)}</span>
                        <button
                          type="button"
                          className="queue-item-del"
                          onClick={(e) => {
                            e.stopPropagation();
                            onRemoveQueueTrack(tr.queueEntryId || tr.id);
                          }}
                          title="从队列移除"
                          aria-label="移除"
                        >
                          <X size={13} />
                        </button>
                      </div>
                    );
                  })}
                </div>
              </>
            ) : (
              <div className="queue-empty-note">
                {liveStatus.enabled
                  ? 'Apple Music 联动模式下，待播队列由官方 Apple Music 客户端托管；点击上方随机/循环或切歌按钮可联动控制。'
                  : '在主页、歌单或搜索中点击歌曲即可自动生成待播队列，也可在任意歌曲右侧点击「+」插入为下一首播放。'}
              </div>
            )}

            {/* Recently Played Quick Jump */}
            {recentTracks.length > 0 && (
              <>
                <div className="queue-section-label">最近播放 ({recentTracks.length})</div>
                <div className="queue-list">
                  {recentTracks.slice(0, 15).map((item, idx) => {
                    const art = getArtworkProxyUrl(item.artworkUrl);
                    return (
                      <div
                        key={`${item.id}-recent-${idx}`}
                        className="queue-item-row"
                        onClick={() => onPlayLibraryItem(item)}
                      >
                        <div className="queue-item-thumb-wrap">
                          {art ? (
                            <img className="queue-item-thumb" src={art} alt={item.title} loading="lazy" />
                          ) : (
                            <div className="queue-item-thumb placeholder">
                              <Music2 size={14} />
                            </div>
                          )}
                          <span className="queue-item-play-overlay">
                            <Play size={12} fill="currentColor" />
                          </span>
                        </div>
                        <div className="queue-item-meta">
                          <div className="queue-item-title">{item.title}</div>
                          <div className="queue-item-artist">
                            {item.artist}
                            {item.backend === 'smtc' ? ' · Apple Music' : ''}
                          </div>
                        </div>
                        <span className="queue-item-dur">{fmtDur(item.durationSec)}</span>
                      </div>
                    );
                  })}
                </div>
              </>
            )}
          </div>
        </aside>
      </div>
    );
  }
);

QueueDrawer.displayName = 'QueueDrawer';
