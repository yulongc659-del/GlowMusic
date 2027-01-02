import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  Check,
  ChevronLeft,
  Disc3,
  ListPlus,
  Loader2,
  Mic2,
  MoreHorizontal,
  Play,
  Plus,
  RefreshCw,
  Shuffle,
  Star,
  X,
} from 'lucide-react';
import { extractPaletteFromImage } from '../core/colorExtractor';
import {
  fetchAlbumProfile,
  getArtworkProxyUrl,
  type AlbumProfile,
  type CatalogTrack,
  type LibraryTrackItem,
  type StorefrontCode,
} from '../core/musicPlatformApi';

export interface AlbumRouteTarget {
  backend: string;
  id: string;
  title: string;
  artist: string;
  artworkUrl?: string;
}

interface AlbumDetailViewProps {
  target: AlbumRouteTarget;
  storefront: StorefrontCode;
  currentTrackId: string;
  isPlaying: boolean;
  playbackHint?: string;
  isTrackFavorited: (track: { id?: string; rawId?: string; title?: string; artist?: string; backend?: string }) => boolean;
  isTrackInLocalLibrary?: (track: { id?: string; title?: string; artist?: string; backend?: string }) => boolean;
  onBack: () => void;
  onPlayTrack: (track: CatalogTrack, queue?: CatalogTrack[]) => void;
  onPlayNext: (track: CatalogTrack) => void;
  onAddAlbumToQueue: (tracks: CatalogTrack[], albumTitle: string) => void;
  onToggleFavoriteItem: (item: LibraryTrackItem) => void;
  onToggleLocalLibraryItem?: (item: LibraryTrackItem) => void;
  onOpenArtist: (opts: {
    backend: string;
    id: string;
    name: string;
    artworkUrl?: string;
  }) => void;
}

const LosslessWavesIcon: React.FC = () => (
  <svg width="13" height="9" viewBox="0 0 18 12" fill="none" aria-hidden="true">
    <path
      d="M1 8.5C2.8 8.5 3.6 3.5 5.6 3.5C7.6 3.5 8.4 8.5 10.4 8.5C12.4 8.5 13.2 3.5 15.2 3.5C16.1 3.5 16.6 5.2 17 6.5"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
    />
    <path
      d="M1 5.5C2.5 5.5 3.6 10 5.6 10C7.6 10 8.5 2 10.5 2C12.5 2 13.4 9.5 15.2 9.5C16.1 9.5 16.6 8 17 6.8"
      stroke="currentColor"
      strokeWidth="1.3"
      strokeLinecap="round"
      opacity="0.65"
    />
  </svg>
);

function fmtDur(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return '--:--';
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

function rgbTupleToCss(rgb: [number, number, number]): string {
  const r = Math.round(Math.max(0, Math.min(1, rgb[0])) * 255);
  const g = Math.round(Math.max(0, Math.min(1, rgb[1])) * 255);
  const b = Math.round(Math.max(0, Math.min(1, rgb[2])) * 255);
  return `${r}, ${g}, ${b}`;
}

export const AlbumDetailView: React.FC<AlbumDetailViewProps> = ({
  target,
  storefront,
  currentTrackId,
  isPlaying,
  playbackHint,
  isTrackFavorited,
  isTrackInLocalLibrary,
  onBack,
  onPlayTrack,
  onPlayNext,
  onAddAlbumToQueue,
  onToggleFavoriteItem,
  onToggleLocalLibraryItem,
  onOpenArtist,
}) => {
  const [profile, setProfile] = useState<AlbumProfile | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [themeRgb, setThemeRgb] = useState<string>('92, 74, 62');
  const [showNotesModal, setShowNotesModal] = useState(false);
  const [openMenuIdx, setOpenMenuIdx] = useState<number | null>(null);
  const reqSeqRef = useRef(0);

  const loadData = async (force = false) => {
    const seq = ++reqSeqRef.current;
    setLoading(true);
    setError('');
    try {
      const data = await fetchAlbumProfile(
        {
          backend: target.backend,
          id: target.id,
          title: target.title,
          artist: target.artist,
          storefront,
        },
        force
      );
      if (seq !== reqSeqRef.current) return;
      setProfile(data);
    } catch (err) {
      if (seq !== reqSeqRef.current) return;
      setError((err as Error).message || '加载专辑详情失败');
    } finally {
      if (seq === reqSeqRef.current) {
        setLoading(false);
      }
    }
  };

  useEffect(() => {
    setProfile(null);
    setOpenMenuIdx(null);
    void loadData(false);
    return () => {
      reqSeqRef.current += 1;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [target.backend, target.id, target.title, target.artist, storefront]);

  const displayTitle = (profile?.title || target.title || '专辑').trim();
  const displayArtist = (profile?.artist || target.artist || '未知艺人').trim();
  const displayArtworkRaw = (profile?.artworkUrl || target.artworkUrl || '').trim();
  const displayArtworkUrl = getArtworkProxyUrl(displayArtworkRaw);

  useEffect(() => {
    if (!displayArtworkUrl) return;
    let cancelled = false;
    void extractPaletteFromImage(displayArtworkUrl).then((pal) => {
      if (cancelled || !pal?.colors?.length) return;
      const c = pal.colors[0];
      const lifted: [number, number, number] = [
        Math.min(0.56, c[0] * 1.28 + 0.06),
        Math.min(0.56, c[1] * 1.28 + 0.06),
        Math.min(0.58, c[2] * 1.28 + 0.06),
      ];
      setThemeRgb(rgbTupleToCss(lifted));
    });
    return () => {
      cancelled = true;
    };
  }, [displayArtworkUrl]);

  const tracks = profile?.tracks || [];

  // Multi-disc grouping (only shows disc headers when distinctDiscs > 1, matching AlbumDetailView.swift)
  const discSections = useMemo(() => {
    if (!tracks.length) return [];
    const distinctDiscs = new Set(tracks.map((t) => t.discNumber ?? 1));
    if (distinctDiscs.size <= 1) {
      return [{ disc: 1, tracks, startIdx: 0 }];
    }
    const groups: { disc: number; tracks: CatalogTrack[]; startIdx: number }[] = [];
    let cursor = 0;
    for (const tr of tracks) {
      const d = tr.discNumber ?? 1;
      const last = groups[groups.length - 1];
      if (last && last.disc === d) {
        last.tracks.push(tr);
      } else {
        groups.push({ disc: d, tracks: [tr], startIdx: cursor });
      }
      cursor += 1;
    }
    return groups;
  }, [tracks]);

  const totalMinutes = useMemo(() => {
    const totalSec = tracks.reduce((sum, t) => sum + Math.max(0, t.durationSec || 0), 0);
    return Math.max(1, Math.round(totalSec / 60));
  }, [tracks]);

  const toLibraryItem = (tr: CatalogTrack): LibraryTrackItem => ({
    id: tr.id,
    rawId: tr.rawId,
    mediaMid: tr.mediaMid,
    qqSongId: tr.qqSongId,
    kugouFileId: tr.kugouFileId,
    kugouHqHash: tr.kugouHqHash,
    kugouSqHash: tr.kugouSqHash,
    kugouAlbumId: tr.kugouAlbumId,
    kugouAlbumAudioId: tr.kugouAlbumAudioId,
    backend: tr.backend,
    title: tr.title,
    artist: tr.artist,
    album: tr.album || displayTitle,
    durationSec: tr.durationSec,
    artworkUrl: tr.artworkUrl || displayArtworkRaw,
    previewUrl: tr.previewUrl,
    traits: tr.traits,
  });

  const handleShufflePlay = () => {
    if (!tracks.length) return;
    const copy = [...tracks];
    for (let i = copy.length - 1; i > 0; i -= 1) {
      const j = Math.floor(Math.random() * (i + 1));
      [copy[i], copy[j]] = [copy[j], copy[i]];
    }
    onPlayTrack(copy[0], copy);
  };

  return (
    <div
      className="imm-page-scroll album-imm-page"
      style={{ '--imm-theme-rgb': themeRgb } as React.CSSProperties}
      onClick={() => setOpenMenuIdx(null)}
    >
      {/* Floating Top-Left Frosted Back Button */}
      <div className="imm-floating-nav">
        <button
          type="button"
          className="imm-back-btn"
          onClick={onBack}
          aria-label="返回上一页"
          title="返回"
        >
          <ChevronLeft size={21} strokeWidth={2.2} />
        </button>
        {playbackHint && (
          <div className="imm-toast-pill" role="status">
            {playbackHint}
          </div>
        )}
      </div>

      <div className="imm-content-container album-imm-container">
        {/* Horizontal iPad Album Hero Header (1:1 Screenshot 6) */}
        <header className="album-hero-header">
          <div className="album-hero-cover-wrap">
            {displayArtworkUrl ? (
              <img className="album-hero-cover" src={displayArtworkUrl} alt={displayTitle} />
            ) : (
              <div className="album-hero-cover placeholder">
                <Disc3 size={56} />
              </div>
            )}
          </div>

          <div className="album-hero-info">
            <h1 className="album-hero-title">{displayTitle}</h1>

            <button
              type="button"
              className="album-hero-artist-btn"
              onClick={() =>
                onOpenArtist({
                  backend: profile?.backend || target.backend,
                  id: profile?.artistId || '',
                  name: displayArtist,
                  artworkUrl: displayArtworkRaw,
                })
              }
              title={`前往艺人：${displayArtist}`}
            >
              {displayArtist}
            </button>

            <div className="album-meta-badges">
              {profile?.genre && <span>{profile.genre}</span>}
              {profile?.genre && profile?.releaseYear && <span className="album-meta-dot">·</span>}
              {profile?.releaseYear && <span>{profile.releaseYear}年</span>}
              {(profile?.isHiRes || profile?.isLossless) && (
                <>
                  {(profile?.genre || profile?.releaseYear) && (
                    <span className="album-meta-dot">·</span>
                  )}
                  <span className="album-lossless-tag">
                    <LosslessWavesIcon />
                    <span>{profile.isHiRes ? '高解析度无损' : '无损'}</span>
                  </span>
                </>
              )}
            </div>

            {tracks.length > 0 && (
              <div className="album-hero-actions">
                <button
                  type="button"
                  className="album-circle-btn"
                  onClick={handleShufflePlay}
                  title="随机播放专辑"
                  aria-label="随机播放专辑"
                >
                  <Shuffle size={18} strokeWidth={2} />
                </button>

                <button
                  type="button"
                  className="album-play-pill-btn"
                  onClick={() => onPlayTrack(tracks[0], tracks)}
                  aria-label="顺序播放专辑"
                >
                  <Play size={16} fill="currentColor" strokeWidth={1.6} />
                  <span>播放</span>
                </button>

                <button
                  type="button"
                  className="album-circle-btn"
                  onClick={() => onAddAlbumToQueue(tracks, displayTitle)}
                  title="将整张专辑加入待播列表"
                  aria-label="加入待播列表"
                >
                  <Plus size={20} strokeWidth={2.1} />
                </button>
              </div>
            )}
          </div>
        </header>

        {loading && tracks.length === 0 ? (
          <div className="imm-state-box">
            <Loader2 size={26} className="pl-spin" />
            <span>正在加载专辑曲目…</span>
          </div>
        ) : error && tracks.length === 0 ? (
          <div className="imm-state-box">
            <div className="imm-error-msg">{error}</div>
            <button type="button" className="imm-glass-pill-btn" onClick={() => void loadData(true)}>
              <RefreshCw size={14} />
              <span>重新加载</span>
            </button>
          </div>
        ) : (
          <>
            {/* Editorial Notes 2-line preview + inline 更多 (1:1 Screenshot 6) */}
            {profile?.editorialNotes && (
              <button
                type="button"
                className="album-notes-preview"
                onClick={() => setShowNotesModal(true)}
              >
                <span className="album-notes-text">{profile.editorialNotes}</span>
                <span className="album-notes-more">更多</span>
              </button>
            )}

            {/* Numbered Hairline-Separated Tracklist */}
            <div className="album-tracklist">
              {discSections.map((sec) => (
                <div key={sec.disc} className="album-disc-group">
                  {discSections.length > 1 && (
                    <div className="album-disc-header">光盘 {sec.disc}</div>
                  )}
                  <div className="album-track-divider first" />
                  {sec.tracks.map((tr, idx) => {
                    const globalIdx = sec.startIdx + idx;
                    const active = currentTrackId === tr.id;
                    const fav = isTrackFavorited(tr);
                    const inLib = isTrackInLocalLibrary ? isTrackInLocalLibrary(tr) : false;
                    const num = tr.trackNumber ?? idx + 1;
                    return (
                      <div
                        key={`${tr.id}-${globalIdx}`}
                        className={`album-track-row ${active ? 'active' : ''}`}
                        onClick={() => onPlayTrack(tr, tracks)}
                      >
                        <div className="album-track-num-col">
                          <span className={`album-active-dot ${active ? 'visible' : ''}`}>•</span>
                          <span className="album-track-num">{num}</span>
                        </div>

                        <div className="album-track-main">
                          <button
                            type="button"
                            className="imm-track-play-btn album-track-title"
                            onClick={(e) => {
                              e.stopPropagation();
                              onPlayTrack(tr, tracks);
                            }}
                            aria-label={`播放 ${tr.title}`}
                          >
                            {tr.title}
                            {active && isPlaying && (
                              <span className="album-playing-pill">播放中</span>
                            )}
                          </button>
                          {tr.artist &&
                            tr.artist.toLowerCase() !== displayArtist.toLowerCase() && (
                              <div className="album-track-artist">{tr.artist}</div>
                            )}
                        </div>

                        <span className="album-track-dur">{fmtDur(tr.durationSec)}</span>

                        <div
                          className="album-track-menu-anchor"
                          onClick={(e) => e.stopPropagation()}
                        >
                          <button
                            type="button"
                            className="imm-row-icon-btn"
                            onClick={() =>
                              setOpenMenuIdx((cur) => (cur === globalIdx ? null : globalIdx))
                            }
                            aria-label="曲目更多操作"
                          >
                            <MoreHorizontal size={17} />
                          </button>

                          {openMenuIdx === globalIdx && (
                            <div className="album-row-popover">
                              <button
                                type="button"
                                className="dual-menu-row"
                                onClick={() => {
                                  setOpenMenuIdx(null);
                                  onPlayNext(tr);
                                }}
                              >
                                <ListPlus size={15} />
                                <span>下一首播放</span>
                              </button>
                              <button
                                type="button"
                                className="dual-menu-row"
                                onClick={() => {
                                  setOpenMenuIdx(null);
                                  onToggleFavoriteItem(toLibraryItem(tr));
                                }}
                              >
                                <Star size={15} fill={fav ? 'currentColor' : 'none'} />
                                <span>{fav ? '取消喜欢' : '喜欢'}</span>
                              </button>
                              {onToggleLocalLibraryItem && (
                                <button
                                  type="button"
                                  className="dual-menu-row"
                                  onClick={() => {
                                    setOpenMenuIdx(null);
                                    onToggleLocalLibraryItem(toLibraryItem(tr));
                                  }}
                                >
                                  {inLib ? <Check size={15} /> : <Plus size={15} />}
                                  <span>{inLib ? '从资料库移除' : '添加到资料库'}</span>
                                </button>
                              )}
                              <button
                                type="button"
                                className="dual-menu-row"
                                onClick={() => {
                                  setOpenMenuIdx(null);
                                  onOpenArtist({
                                    backend: tr.backend,
                                    id: tr.artistId || profile?.artistId || '',
                                    name: tr.artist || displayArtist,
                                    artworkUrl: tr.artworkUrl || displayArtworkRaw,
                                  });
                                }}
                              >
                                <Mic2 size={15} />
                                <span>前往艺人</span>
                              </button>
                            </div>
                          )}
                        </div>
                      </div>
                    );
                  })}
                </div>
              ))}
            </div>

            {/* Album Footer Metadata */}
            {profile && (
              <footer className="album-footer-meta">
                {profile.releaseDate && <div>{profile.releaseDate}</div>}
                <div>
                  {tracks.length} 首歌曲 · {totalMinutes} 分钟
                </div>
                {profile.copyright && <div className="album-copyright">{profile.copyright}</div>}
              </footer>
            )}
          </>
        )}
      </div>

      {/* Editorial Notes Full Modal */}
      {showNotesModal && profile?.editorialNotes && (
        <div className="imm-modal-backdrop" onClick={() => setShowNotesModal(false)}>
          <div className="imm-modal-card" onClick={(e) => e.stopPropagation()}>
            <div className="imm-modal-head">
              <h3>{displayTitle}</h3>
              <button
                type="button"
                className="imm-modal-close"
                onClick={() => setShowNotesModal(false)}
                aria-label="关闭"
              >
                <X size={17} />
              </button>
            </div>
            <div className="imm-modal-body">{profile.editorialNotes}</div>
          </div>
        </div>
      )}
    </div>
  );
};
