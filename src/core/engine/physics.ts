import type { EngineConfig } from '../config';

// 1:1 aligned to iOS 26.1 Apple Music DOF profile (MusicApplication 0x98bc78..0x98c220):
// active 0pt, +1 = 2.0pt (0.50), +2 & all sung lines = 3.0pt (0.75), +3+ = 4.0pt (1.00).
const UPCOMING_LYRIC_FOCUS = [
  { blurFraction: 0.50, opacity: 0.54 },
  { blurFraction: 0.75, opacity: 0.42 },
  { blurFraction: 1.00, opacity: 0.33 },
  { blurFraction: 1.00, opacity: 0.26 },
  { blurFraction: 1.00, opacity: 0.20 },
];

const SUNG_LYRIC_FOCUS = [
  { blurFraction: 0.75, opacity: 0.48 },
  { blurFraction: 0.75, opacity: 0.36 },
  { blurFraction: 0.75, opacity: 0.28 },
  { blurFraction: 0.75, opacity: 0.22 },
  { blurFraction: 0.75, opacity: 0.18 },
];

export function maxAppleBlurPt(config: EngineConfig): number {
  return (4.0 * Math.max(0, config.maxDofBlurPx)) / 5.5;
}

export interface AppleLineChangeSpring {
  stiffness: number;
  damping: number;
  response: number;
  dampingRatio: number;
  leadSec: number;
}

/**
 * 1:1 Apple Music iOS 26.1 adaptive line-change spring (0x98b858 + 0x905f60 + 0x918a00):
 * - Word-synced (TTML/YRC): gap in [0.20, 0.75] interpolates zeta 0.90->0.78, response 0.48s->0.75s.
 * - Line-synced (LRC): mass=1, stiffness=100, damping=18 (zeta=0.90).
 */
export function appleLineChangeSpring(
  gapSec: number,
  isWordSynced: boolean,
  config?: Pick<EngineConfig, 'springStiffness' | 'springDamping'>
): AppleLineChangeSpring {
  const safeGap = Number.isFinite(gapSec) ? Math.max(0, gapSec) : 0.75;
  let baseK: number;
  let baseZeta: number;
  let baseResponse: number;
  let baseLead: number;

  if (isWordSynced) {
    const u = safeGap < 0.2 ? 0 : Math.min(1, Math.max(0, (Math.min(safeGap, 0.75) - 0.2) / 0.55));
    baseZeta = 0.78 + (1 - u) * 0.12;
    baseResponse = 0.48 + u * 0.27;
    const omega = (2 * Math.PI) / baseResponse;
    baseK = omega * omega;
    baseLead = 0.42 + u * 0.22;
  } else {
    baseK = 100;
    baseZeta = 18 / (2 * Math.sqrt(100));
    baseResponse = (2 * Math.PI) / Math.sqrt(100);
    baseLead = 0.48;
  }

  const defaultK = 175;
  const defaultZeta = 26.2 / (2 * Math.sqrt(defaultK));
  const userK = Math.max(1, config?.springStiffness ?? defaultK);
  const userZeta = Math.max(0.2, (config?.springDamping ?? 26.2) / (2 * Math.sqrt(userK)));
  const kScale = Math.min(2.2, Math.max(0.35, userK / defaultK));
  const zetaScale = Math.min(1.4, Math.max(0.55, userZeta / defaultZeta));

  const finalK = baseK * kScale;
  const finalZeta = Math.min(1.15, Math.max(0.55, baseZeta * zetaScale));
  const finalC = 2 * finalZeta * Math.sqrt(finalK);
  return {
    stiffness: finalK,
    damping: finalC,
    response: (2 * Math.PI) / Math.sqrt(finalK),
    dampingRatio: finalZeta,
    leadSec: baseLead,
  };
}

export function dofLevelFromBlurPt(blurPt: number): number {
  if (!Number.isFinite(blurPt) || blurPt <= 0) return 0;
  if (blurPt <= 2.0) return blurPt * 0.5;
  if (blurPt <= 3.0) return 1.0 + (blurPt - 2.0);
  return Math.min(3.0, 2.0 + (blurPt - 3.0));
}

export interface LineSpringState {
  /** Pure floating-point animated vertical position (NEVER rounded to integer px) */
  y: number;
  vy: number;
  targetY: number;
  delayedTargetY: number;
  activateAtSec: number;

  /** Smoothly interpolated visual optics */
  blur: number;
  opacity: number;
  scale: number;
}

export interface InterludeScrollFocus {
  docY: number;
  nextLineIndex: number;
  weight: number;
  gapPx: number;
}

/**
 * Critically damped Semi-implicit Euler cascade spring scroll & progressive DOF state machine.
 * Fixed sub-stepping (<= 1/240s) + pure float32 coordinates eliminate micro-jitter at 120Hz+.
 */
export class CascadeSpringScrollEngine {
  private states: LineSpringState[] = [];
  private activeLineIndex = 0;
  private lastAnchorLineIndex = -1;
  private focusInitialized = false;
  private activeTransitionK = 171.34;
  private activeTransitionC = 23.56;

  private browsing = false;
  private browseOffsetY = 0;
  private browseVelocityY = 0;
  private directBrowseOriginY: number | undefined;
  private lastInteractionPerfSec = 0;
  private totalContentHeight = 0;
  private interludeGapPx = 0;
  private viewportHeight = 874;
  private anchorYRatio = 0.25;

  public setAnchorYRatio(ratio: number): void {
    if (Number.isFinite(ratio)) {
      this.anchorYRatio = Math.max(0.1, Math.min(0.6, ratio));
    }
  }

  public reset(
    lineLayoutYs: number[],
    viewportHeight: number,
    totalContentHeight: number,
    anchorDocY = lineLayoutYs[0],
  ): void {
    this.viewportHeight = viewportHeight;
    this.totalContentHeight = totalContentHeight;
    this.interludeGapPx = 0;
    this.activeLineIndex = 0;
    this.lastAnchorLineIndex = 0;
    this.focusInitialized = false;
    this.browsing = false;
    this.browseVelocityY = 0;
    this.directBrowseOriginY = undefined;

    const anchorY = viewportHeight * this.anchorYRatio;
    const baseScroll = anchorDocY === undefined ? 0 : anchorDocY - anchorY;
    this.browseOffsetY = baseScroll;

    this.states = lineLayoutYs.map((ly) => {
      const y = ly - baseScroll;
      return {
        y,
        vy: 0,
        targetY: y,
        delayedTargetY: y,
        activateAtSec: 0,
        blur: 0,
        opacity: 1,
        scale: 1,
      };
    });
  }

  public updateLayoutMetrics(
    lineLayoutYs: number[],
    viewportHeight: number,
    totalContentHeight: number
  ): void {
    this.viewportHeight = viewportHeight;
    this.totalContentHeight = totalContentHeight;
    if (this.states.length !== lineLayoutYs.length) {
      this.reset(lineLayoutYs, viewportHeight, totalContentHeight);
    }
  }

  public isBrowsing(): boolean {
    return this.browsing;
  }

  private clampBrowseOffset(offsetY: number): number {
    // The playback anchor can start outside the usual browse bounds, especially at the first line.
    const minScroll = Math.min(-this.viewportHeight * 0.22, this.directBrowseOriginY ?? Infinity);
    const maxScroll = Math.max(
      minScroll, this.totalContentHeight + this.interludeGapPx - this.viewportHeight * 0.45,
      this.directBrowseOriginY ?? -Infinity,
    );
    return Math.max(minScroll, Math.min(maxScroll, offsetY));
  }

  public applyUserScroll(deltaY: number, nowPerfSec: number, direct = false): void {
    if (!this.browsing) {
      this.browsing = true;
      this.browseVelocityY = 0;
    }
    this.lastInteractionPerfSec = nowPerfSec;
    this.directBrowseOriginY = direct ? this.directBrowseOriginY ?? this.browseOffsetY : undefined;
    this.browseOffsetY = this.clampBrowseOffset(this.browseOffsetY + deltaY);
    this.browseVelocityY = direct ? 0 : deltaY * 5.2;
  }

  public exitBrowsing(targetLineIdx?: number): void {
    this.browsing = false;
    this.browseVelocityY = 0;
    this.directBrowseOriginY = undefined;
    if (targetLineIdx !== undefined) {
      this.lastAnchorLineIndex = -1;
      this.activeLineIndex = targetLineIdx;
    }
  }

  public getStates(): readonly LineSpringState[] {
    return this.states;
  }

  public step(
    dtSec: number,
    nowPerfSec: number,
    activeLineIndex: number,
    lineLayoutYs: number[],
    config: EngineConfig,
    interludeFocus?: InterludeScrollFocus,
    transitionGapSec?: number,
    isWordSynced = true
  ): void {
    const previousGapPx = this.interludeGapPx;
    this.interludeGapPx = interludeFocus?.gapPx ?? 0;
    if (this.states.length === 0 || lineLayoutYs.length === 0) return;

    const clampedDt = Math.min(0.05, Math.max(0.0005, dtSec));
    const anchorY = this.viewportHeight * this.anchorYRatio;

    if (this.browsing && nowPerfSec - this.lastInteractionPerfSec > 4.2) {
      this.browsing = false;
      this.directBrowseOriginY = undefined;
      this.lastAnchorLineIndex = -1;
    }
    const directBrowsing = this.directBrowseOriginY !== undefined;

    const safeActive = Math.max(0, Math.min(lineLayoutYs.length - 1, activeLineIndex));
    const anchorChanged = safeActive !== this.lastAnchorLineIndex;
    this.activeLineIndex = safeActive;

    const focusedScrollY = (interludeFocus?.docY ?? lineLayoutYs[safeActive]) - anchorY;

    if (!this.browsing) {
      this.browseOffsetY = focusedScrollY;
    } else if (Math.abs(this.browseVelocityY) > 0.25 || previousGapPx !== this.interludeGapPx) {
      const inertia = Math.abs(this.browseVelocityY) > 0.25 ? this.browseVelocityY * clampedDt : 0;
      this.browseOffsetY = this.clampBrowseOffset(this.browseOffsetY + inertia);
      this.browseVelocityY *= Math.exp(-9.0 * clampedDt);
    }

    const cascadeDelaySec = config.lineCascadeDelayMs * 0.001;
    let scrollDeltaY = 0;
    let firstVisibleIdx = safeActive;
    let lastVisibleIdx = safeActive;
    if (!this.browsing && anchorChanged) {
      const adaptive = appleLineChangeSpring(transitionGapSec ?? 0.2, isWordSynced, config);
      this.activeTransitionK = adaptive.stiffness;
      this.activeTransitionC = adaptive.damping;
      const targetDesiredY = lineLayoutYs[safeActive] - focusedScrollY;
      const rawDeltaY = this.states[safeActive].y - targetDesiredY;
      scrollDeltaY = Math.abs(rawDeltaY) < 1 ? 0 : rawDeltaY;
      let foundVisible = false;
      for (let idx = 0; idx < this.states.length; idx++) {
        const sy = this.states[idx].y;
        if (sy >= -36 && sy <= this.viewportHeight + 36) {
          if (!foundVisible) {
            firstVisibleIdx = idx;
            foundVisible = true;
          }
          lastVisibleIdx = idx;
        }
      }
      if (!foundVisible) {
        firstVisibleIdx = safeActive;
        lastVisibleIdx = safeActive;
      }
    }
    const k = this.activeTransitionK;
    const c = this.activeTransitionC;

    for (let i = 0; i < this.states.length; i++) {
      const st = this.states[i];
      const desiredY = this.browsing
        ? lineLayoutYs[i] - this.browseOffsetY
        : lineLayoutYs[i] - focusedScrollY;

      // Move the glyphs with each direct delta. The spring only resolves residual motion.
      if (directBrowsing) st.y += desiredY - st.targetY;
      st.targetY = desiredY;

      if (this.browsing) {
        st.delayedTargetY = desiredY;
        st.activateAtSec = nowPerfSec;
      } else if (anchorChanged) {
        if (scrollDeltaY < 0) {
          const revRank = Math.max(0, lastVisibleIdx - i);
          const revOrder = Math.max(0, revRank - 1);
          st.activateAtSec = nowPerfSec + Math.min(revOrder, 10) * (cascadeDelaySec * 0.5);
        } else {
          const anchorStart = Math.max(firstVisibleIdx, safeActive - 1);
          const rank = Math.max(0, i - anchorStart);
          const order = Math.max(0, rank - 1);
          st.activateAtSec = nowPerfSec + Math.min(order, 9) * cascadeDelaySec;
        }
      }

      if (nowPerfSec >= st.activateAtSec) {
        st.delayedTargetY = st.targetY;
      }
    }

    if (anchorChanged && !this.browsing) {
      this.lastAnchorLineIndex = safeActive;
    }

    const maxStep = 1 / 240;
    const subSteps = Math.max(1, Math.ceil(clampedDt / maxStep));
    const h = clampedDt / subSteps;

    const browseK = directBrowsing ? Math.max(k * 10, 1800) : Math.max(k * 1.6, 280);
    const browseC = 2 * Math.sqrt(browseK) * 1.02;

    for (let i = 0; i < this.states.length; i++) {
      const st = this.states[i];
      const effK = this.browsing ? browseK : k;
      const effC = this.browsing ? browseC : c;

      for (let s = 0; s < subSteps; s++) {
        const force = effK * (st.delayedTargetY - st.y) - effC * st.vy;
        st.vy += force * h;
        st.y += st.vy * h;
      }

      if (Math.abs(st.delayedTargetY - st.y) < 0.002 && Math.abs(st.vy) < 0.01) {
        st.y = st.delayedTargetY;
        st.vy = 0;
      }

      const lineDist = Math.abs(i - safeActive);
      const maxBlurPt = maxAppleBlurPt(config);

      let targetBlur = 0;
      let targetOpacity = 1.0;
      let targetScale = 1.0;

      if (this.browsing) {
        targetOpacity = i === safeActive ? 1.0 : 0.78;
      } else {
        if (lineDist > 0) {
          const profile = i < safeActive ? SUNG_LYRIC_FOCUS : UPCOMING_LYRIC_FOCUS;
          const focus = profile[Math.min(lineDist, profile.length) - 1];
          targetBlur = maxBlurPt * focus.blurFraction;
          targetOpacity = focus.opacity;
          targetScale = Math.max(0.955, 1.0 - lineDist * 0.011);
        }
        if (interludeFocus) {
          const relative = i - interludeFocus.nextLineIndex;
          const profile = relative < 0 ? SUNG_LYRIC_FOCUS : UPCOMING_LYRIC_FOCUS;
          const dist = relative < 0 ? -relative : relative + 1;
          const focus = profile[Math.min(dist, profile.length) - 1];
          const weight = interludeFocus.weight;
          targetBlur += (maxBlurPt * focus.blurFraction - targetBlur) * weight;
          targetOpacity += (focus.opacity - targetOpacity) * weight;
          targetScale += (Math.max(0.955, 1.0 - dist * 0.011) - targetScale) * weight;
        }
      }

      if (!this.focusInitialized) {
        st.blur = targetBlur;
        st.opacity = targetOpacity;
        st.scale = targetScale;
        continue;
      }

      // Match Apple Music's snappy 0.12s DOF transition.
      const blurRate = this.browsing ? 24 : targetBlur < st.blur ? 20 : 14;
      const blurLerp = 1 - Math.exp(-blurRate * clampedDt);
      const opLerp = 1 - Math.exp(-(this.browsing ? 14 : 11) * clampedDt);
      st.blur += (targetBlur - st.blur) * blurLerp;
      st.opacity += (targetOpacity - st.opacity) * opLerp;
      st.scale += (targetScale - st.scale) * opLerp;
    }
    this.focusInitialized = true;
  }
}
