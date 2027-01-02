import React, { useEffect, useRef, useState } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  Disc3,
  Info,
  ListPlus,
  Loader2,
  Music2,
  Play,
  RefreshCw,
  Star,
  X,
} from 'lucide-react';
import { extractPaletteFromImage } from '../core/colorExtractor';
import {
  fetchArtistProfile,
  getArtworkProxyUrl,
  type ArtistProfile,
  type CatalogCard,
  type CatalogTrack,
  type LibraryTrackItem,
  type StorefrontCode,
} from '../core/musicPlatformApi';

export interface ArtistRouteTarget {
  backend: string;
  id: string;
  name: string;
  artworkUrl?: string;
}

interface ArtistDetailViewProps {
  target: ArtistRouteTarget;
  storefront: StorefrontCode;
  currentTrackId: string;
  isPlaying: boolean;
  playbackHint?: string;
  isTrackFavorited: (track: { id?: string; rawId?: string; title?: string; artist?: string; backend?: string }) => boolean;
  onBack: () => void;
  onPlayTrack: (track: CatalogTrack, queue?: CatalogTrack[]) => void;
  onPlayNext: (track: CatalogTrack) => void;
  onToggleFavoriteItem: (item: LibraryTrackItem) => void;
  onOpenAlbum: (opts: {
    backend: string;
    id: string;
    title: string;
    artist: string;
    artworkUrl?: string;
  }) => void;
}

function fmtDur(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return '--:--';
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

function cleanTrackSubtitle(tr: CatalogTrack): string {
  const raw = (tr.album || '').trim();
  if (!raw || /勋章|上线|主题曲|国语版|叫一个/.test(raw)) return tr.artist;
  return raw;
}

function rgbTupleToCss(rgb: [number, number, number]): string {
  const r = Math.round(Math.max(0, Math.min(1, rgb[0])) * 255);
  const g = Math.round(Math.max(0, Math.min(1, rgb[1])) * 255);
  const b = Math.round(Math.max(0, Math.min(1, rgb[2])) * 255);
  return `${r}, ${g}, ${b}`;
}

export const ArtistDetailView: React.FC<ArtistDetailViewProps> = ({
  target,
  storefront,
  currentTrackId,
  isPlaying,
  playbackHint,
  isTrackFavorited,
  onBack,
  onPlayTrack,
  onPlayNext,
  onToggleFavoriteItem,
  onOpenAlbum,
}) => {
  const [profile, setProfile] = useState<ArtistProfile | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [themeRgb, setThemeRgb] = useState<string>('78, 102, 118');
  const [showBioModal, setShowBioModal] = useState(false);
  const [showAllSongs, setShowAllSongs] = useState(false);
  const [expandedGridTitle, setExpandedGridTitle] = useState<'albums' | 'singles' | null>(null);
  const [artistStarred, setArtistStarred] = useState(false);
  const [heroImgIdx, setHeroImgIdx] = useState(0);
  const reqSeqRef = useRef(0);

  const legacyStorageKey = `glow_starred_artist_${target.backend}_${(target.id || target.name).toLowerCase()}`;
  const unifiedStorageKey = profile
    ? `glow_starred_artist_${profile.backend}_${(profile.id || profile.name).toLowerCase()}`
    : legacyStorageKey;

  useEffect(() => {
    try {
      const starred =
        window.localStorage.getItem(unifiedStorageKey) === '1' ||
        window.localStorage.getItem(legacyStorageKey) === '1';
      setArtistStarred(starred);
    } catch {
      setArtistStarred(false);
    }
  }, [unifiedStorageKey, legacyStorageKey]);

  const loadData = async (force = false) => {
    const seq = ++reqSeqRef.current;
    setLoading(true);
    setError('');
    try {
      const data = await fetchArtistProfile(
        {
          backend: target.backend,
          id: target.id,
          name: target.name,
          storefront,
        },
        force
      );
      if (seq !== reqSeqRef.current) return;
      setProfile(data);
    } catch (err) {
      if (seq !== reqSeqRef.current) return;
      setError((err as Error).message || '加载艺人主页失败');
    } finally {
      if (seq === reqSeqRef.current) {
        setLoading(false);
      }
    }
  };

  useEffect(() => {
    setProfile(null);
    setShowAllSongs(false);
    setExpandedGridTitle(null);
    setHeroImgIdx(0);
    void loadData(false);
    return () => {
      reqSeqRef.current += 1;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [target.backend, target.id, target.name, storefront]);

  const displayName = (profile?.name || target.name || '艺人').trim();
  const heroCandidates = [
    profile?.artworkUrl,
    target.artworkUrl,
    profile?.latestRelease?.artworkUrl,
    profile?.albums?.[0]?.artworkUrl,
    profile?.topSongs?.[0]?.artworkUrl,
  ]
    .map((u) => getArtworkProxyUrl((u || '').trim()))
    .filter((u, i, arr) => Boolean(u) && arr.indexOf(u) === i);
  const displayArtworkUrl = heroCandidates[heroImgIdx] || '';

  useEffect(() => {
    setHeroImgIdx(0);
  }, [profile?.artworkUrl]);

  useEffect(() => {
    if (!displayArtworkUrl) return;
    let cancelled = false;
    void extractPaletteFromImage(displayArtworkUrl).then((pal) => {
      if (cancelled || !pal?.colors?.length) return;
      // Lift primary color gently so ambient wash stays rich and luminous (matching iPad ArtistDetailView)
      const c = pal.colors[0];
      const lifted: [number, number, number] = [
        Math.min(0.62, c[0] * 1.35 + 0.08),
        Math.min(0.62, c[1] * 1.35 + 0.08),
        Math.min(0.66, c[2] * 1.35 + 0.09),
      ];
      setThemeRgb(rgbTupleToCss(lifted));
    });
    return () => {
      cancelled = true;
    };
  }, [displayArtworkUrl]);

  const hasBioInfo = Boolean(
    (profile?.biography && profile.biography.trim()) ||
      profile?.originPlace ||
      profile?.birthDate ||
      profile?.genre
  );

  const toggleStarArtist = () => {
    const next = !artistStarred;
    setArtistStarred(next);
    try {
      window.localStorage.setItem(unifiedStorageKey, next ? '1' : '0');
      window.localStorage.setItem(legacyStorageKey, next ? '1' : '0');
    } catch {}
  };

  const openAlbumCard = (card: CatalogCard) => {
    onOpenAlbum({
      backend: card.backend || profile?.backend || target.backend,
      id: card.id,
      title: card.title,
      artist: displayName,
      artworkUrl: card.artworkUrl,
    });
  };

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
    album: tr.album,
    durationSec: tr.durationSec,
    artworkUrl: tr.artworkUrl,
    previewUrl: tr.previewUrl,
    traits: tr.traits,
  });

  const topSongs = profile?.topSongs || [];
  const visibleSongs = showAllSongs ? topSongs : topSongs.slice(0, 8);

  return (
    <div
      className="imm-page-scroll artist-imm-page"
      style={{ '--imm-theme-rgb': themeRgb } as React.CSSProperties}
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

      {/* Full-Bleed Edge-to-Edge Hero Portrait Melting into Theme Backdrop */}
      <header className="artist-hero-header">
        <div className="artist-hero-media">
          {displayArtworkUrl ? (
            <img
              className="artist-hero-img"
              src={displayArtworkUrl}
              alt={displayName}
              onError={() => setHeroImgIdx((idx) => idx + 1)}
            />
          ) : (
            <div className="artist-hero-fallback" />
          )}
        </div>

        <div className="artist-hero-overlay">
          <h1 className="artist-hero-name">{displayName}</h1>
          <div className="artist-hero-actions">
            <button
              type="button"
              className="artist-circle-btn"
              disabled={!hasBioInfo}
              onClick={() => setShowBioModal(true)}
              title="查看艺人简介"
              aria-label="查看艺人简介"
            >
              <Info size={19} strokeWidth={2.1} />
            </button>

            <button
              type="button"
              className="artist-play-hero-btn"
              disabled={topSongs.length === 0}
              onClick={() => {
                if (topSongs[0]) onPlayTrack(topSongs[0], topSongs);
              }}
              title="播放艺人热门歌曲"
              aria-label="播放艺人热门歌曲"
            >
              <Play size={26} fill="currentColor" strokeWidth={1.6} style={{ marginLeft: 3 }} />
            </button>

            <button
              type="button"
              className={`artist-circle-btn ${artistStarred ? 'starred' : ''}`}
              onClick={toggleStarArtist}
              title={artistStarred ? '取消收藏艺人' : '收藏艺人'}
              aria-label={artistStarred ? '取消收藏艺人' : '收藏艺人'}
            >
              <Star size={19} fill={artistStarred ? 'currentColor' : 'none'} strokeWidth={2} />
            </button>
          </div>
        </div>
      </header>

      <div className="imm-content-container">
        {loading && !profile ? (
          <div className="imm-state-box">
            <Loader2 size={26} className="pl-spin" />
            <span>正在加载艺人主页资料…</span>
          </div>
        ) : error && !profile ? (
          <div className="imm-state-box">
            <div className="imm-error-msg">{error}</div>
            <button type="button" className="imm-glass-pill-btn" onClick={() => void loadData(true)}>
              <RefreshCw size={14} />
              <span>重新加载</span>
            </button>
          </div>
        ) : profile ? (
          <>
            {/* Latest Release Frosted Glass Spotlight Card */}
            {profile.latestRelease && (
              <button
                type="button"
                className="artist-latest-card"
                onClick={() => openAlbumCard(profile.latestRelease!)}
              >
                {profile.latestRelease.artworkUrl ? (
                  <img
                    className="artist-latest-cover"
                    src={getArtworkProxyUrl(profile.latestRelease.artworkUrl)}
                    alt={profile.latestRelease.title}
                  />
                ) : (
                  <div className="artist-latest-cover placeholder">
                    <Disc3 size={28} />
                  </div>
                )}
                <div className="artist-latest-meta">
                  <div className="artist-latest-date">
                    {profile.latestRelease.releaseDate ||
                      (profile.latestRelease.releaseYear ? `${profile.latestRelease.releaseYear}年` : '最新发布')}
                  </div>
                  <div className="artist-latest-title">{profile.latestRelease.title}</div>
                  {profile.latestRelease.trackCount ? (
                    <div className="artist-latest-sub">
                      {profile.latestRelease.trackCount} 首歌曲
                    </div>
                  ) : null}
                </div>
                <span className="artist-latest-chevron">
                  <ChevronRight size={17} strokeWidth={2.2} />
                </span>
              </button>
            )}

            {/* 歌曲排行 */}
            {topSongs.length > 0 && (
              <section className="imm-section">
                <button
                  type="button"
                  className="imm-section-head-btn"
                  onClick={() => setShowAllSongs((v) => !v)}
                >
                  <h2>歌曲排行</h2>
                  <ChevronRight size={18} strokeWidth={2.4} />
                  {topSongs.length > 8 && (
                    <span className="imm-section-count">
                      {showAllSongs ? '收起' : `查看全部 ${topSongs.length} 首`}
                    </span>
                  )}
                </button>

                <div className="artist-songs-list">
                  {visibleSongs.map((tr, idx) => {
                    const active = currentTrackId === tr.id;
                    const fav = isTrackFavorited(tr);
                    const art = getArtworkProxyUrl(tr.artworkUrl);
                    return (
                      <div
                        key={`${tr.id}-${idx}`}
                        className={`artist-song-row ${active ? 'active' : ''}`}
                        onClick={() => onPlayTrack(tr, topSongs)}
                      >
                        <div className="artist-song-cover-wrap">
                          {art ? (
                            <img className="artist-song-cover" src={art} alt={tr.title} loading="lazy" />
                          ) : (
                            <div className="artist-song-cover placeholder">
                              <Music2 size={16} />
                            </div>
                          )}
                          <span className="artist-song-play-mask">
                            <Play size={14} fill="currentColor" />
                          </span>
                        </div>
                        <div className="artist-song-meta">
                          <button
                            type="button"
                            className="imm-track-play-btn artist-song-title"
                            onClick={(e) => {
                              e.stopPropagation();
                              onPlayTrack(tr, topSongs);
                            }}
                            aria-label={`播放 ${tr.title}`}
                          >
                            {active && isPlaying ? '▶ ' : ''}
                            {tr.title}
                          </button>
                          <div className="artist-song-sub">{cleanTrackSubtitle(tr)}</div>
                        </div>
                        <div className="artist-song-actions" onClick={(e) => e.stopPropagation()}>
                          {tr.album && (
                            <button
                              type="button"
                              className="imm-row-icon-btn"
                              onClick={() =>
                                onOpenAlbum({
                                  backend: tr.backend,
                                  id: tr.albumId || tr.kugouAlbumId || '',
                                  title: tr.album,
                                  artist: displayName,
                                  artworkUrl: tr.artworkUrl,
                                })
                              }
                              title={`前往专辑：${tr.album}`}
                            >
                              <Disc3 size={15} />
                            </button>
                          )}
                          <button
                            type="button"
                            className={`imm-row-icon-btn ${fav ? 'favorited' : ''}`}
                            onClick={() => onToggleFavoriteItem(toLibraryItem(tr))}
                            title={fav ? '取消喜欢' : '喜欢'}
                          >
                            <Star size={15} fill={fav ? 'currentColor' : 'none'} />
                          </button>
                          <button
                            type="button"
                            className="imm-row-icon-btn"
                            onClick={() => onPlayNext(tr)}
                            title="下一首播放"
                          >
                            <ListPlus size={15} />
                          </button>
                        </div>
                        <span className="artist-song-dur">{fmtDur(tr.durationSec)}</span>
                      </div>
                    );
                  })}
                </div>
              </section>
            )}

            {/* 代表专辑 */}
            {profile.essentialAlbums.length > 0 && (
              <section className="imm-section">
                <div className="imm-section-head">
                  <h2>代表专辑</h2>
                </div>
                <div className="artist-essential-list">
                  {profile.essentialAlbums.map((alb) => (
                    <button
                      key={`${alb.backend}-${alb.id}`}
                      type="button"
                      className="artist-essential-row"
                      onClick={() => openAlbumCard(alb)}
                    >
                      {alb.artworkUrl ? (
                        <img
                          className="artist-essential-cover"
                          src={getArtworkProxyUrl(alb.artworkUrl)}
                          alt={alb.title}
                          loading="lazy"
                        />
                      ) : (
                        <div className="artist-essential-cover placeholder">
                          <Disc3 size={24} />
                        </div>
                      )}
                      <div className="artist-essential-meta">
                        <div className="artist-essential-title">{alb.title}</div>
                        <div className="artist-essential-sub">
                          {alb.releaseYear
                            ? `${alb.releaseYear}年`
                            : alb.trackCount
                              ? `${alb.trackCount} 首歌曲`
                              : '代表专辑'}
                        </div>
                      </div>
                      <ChevronRight size={16} className="artist-essential-arrow" />
                    </button>
                  ))}
                </div>
              </section>
            )}

            {/* 专辑横栏 */}
            {profile.albums.length > 0 && (
              <section className="imm-section">
                <button
                  type="button"
                  className="imm-section-head-btn"
                  onClick={() =>
                    setExpandedGridTitle((cur) => (cur === 'albums' ? null : 'albums'))
                  }
                >
                  <h2>专辑</h2>
                  <ChevronRight size={18} strokeWidth={2.4} />
                  <span className="imm-section-count">
                    {expandedGridTitle === 'albums' ? '横向浏览' : `全部 ${profile.albums.length} 张`}
                  </span>
                </button>
                <div
                  className={
                    expandedGridTitle === 'albums' ? 'artist-album-grid' : 'artist-album-row'
                  }
                >
                  {profile.albums.map((alb) => (
                    <button
                      key={`${alb.backend}-${alb.id}`}
                      type="button"
                      className="artist-album-card"
                      onClick={() => openAlbumCard(alb)}
                    >
                      <div className="artist-album-cover-wrap">
                        {alb.artworkUrl ? (
                          <img
                            className="artist-album-cover"
                            src={getArtworkProxyUrl(alb.artworkUrl)}
                            alt={alb.title}
                            loading="lazy"
                          />
                        ) : (
                          <div className="artist-album-cover placeholder">
                            <Disc3 size={30} />
                          </div>
                        )}
                      </div>
                      <div className="artist-album-title" title={alb.title}>
                        {alb.title}
                      </div>
                      {alb.releaseYear && (
                        <div className="artist-album-year">{alb.releaseYear}年</div>
                      )}
                    </button>
                  ))}
                </div>
              </section>
            )}

            {/* 单曲与 EP 横栏 */}
            {profile.singlesAndEPs.length > 0 && (
              <section className="imm-section">
                <button
                  type="button"
                  className="imm-section-head-btn"
                  onClick={() =>
                    setExpandedGridTitle((cur) => (cur === 'singles' ? null : 'singles'))
                  }
                >
                  <h2>单曲与 EP</h2>
                  <ChevronRight size={18} strokeWidth={2.4} />
                  <span className="imm-section-count">
                    {expandedGridTitle === 'singles'
                      ? '横向浏览'
                      : `全部 ${profile.singlesAndEPs.length} 张`}
                  </span>
                </button>
                <div
                  className={
                    expandedGridTitle === 'singles' ? 'artist-album-grid' : 'artist-album-row'
                  }
                >
                  {profile.singlesAndEPs.map((alb) => (
                    <button
                      key={`${alb.backend}-${alb.id}`}
                      type="button"
                      className="artist-album-card"
                      onClick={() => openAlbumCard(alb)}
                    >
                      <div className="artist-album-cover-wrap">
                        {alb.artworkUrl ? (
                          <img
                            className="artist-album-cover"
                            src={getArtworkProxyUrl(alb.artworkUrl)}
                            alt={alb.title}
                            loading="lazy"
                          />
                        ) : (
                          <div className="artist-album-cover placeholder">
                            <Disc3 size={30} />
                          </div>
                        )}
                      </div>
                      <div className="artist-album-title" title={alb.title}>
                        {alb.title}
                      </div>
                      {alb.releaseYear && (
                        <div className="artist-album-year">{alb.releaseYear}年</div>
                      )}
                    </button>
                  ))}
                </div>
              </section>
            )}
          </>
        ) : null}
      </div>

      {/* Artist Biography Modal (Info Button) */}
      {showBioModal && profile && (
        <div className="imm-modal-backdrop" onClick={() => setShowBioModal(false)}>
          <div className="imm-modal-card" onClick={(e) => e.stopPropagation()}>
            <div className="imm-modal-head">
              <h3>关于 {displayName}</h3>
              <button
                type="button"
                className="imm-modal-close"
                onClick={() => setShowBioModal(false)}
                aria-label="关闭"
              >
                <X size={17} />
              </button>
            </div>
            {(profile.originPlace || profile.birthDate || profile.genre) && (
              <div className="imm-bio-facts">
                {profile.originPlace && (
                  <div className="imm-bio-fact">
                    <span>地区</span>
                    <strong>{profile.originPlace}</strong>
                  </div>
                )}
                {profile.birthDate && (
                  <div className="imm-bio-fact">
                    <span>出生</span>
                    <strong>{profile.birthDate}</strong>
                  </div>
                )}
                {profile.genre && (
                  <div className="imm-bio-fact">
                    <span>流派</span>
                    <strong>{profile.genre}</strong>
                  </div>
                )}
              </div>
            )}
            <div className="imm-modal-body">
              {profile.biography || '暂无艺人文字简介。'}
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
