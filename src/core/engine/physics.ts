import type { EngineConfig } from '../config';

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

/**
 * Critically damped Semi-implicit Euler cascade spring scroll & progressive DOF state machine.
 * Fixed sub-stepping (<= 1/240s) + pure float32 coordinates eliminate micro-jitter at 120Hz+.
 */
export class CascadeSpringScrollEngine {
  private states: LineSpringState[] = [];
  private activeLineIndex = 0;
  private lastAnchorLineIndex = -1;

  private browsing = false;
  private browseOffsetY = 0;
  private browseVelocityY = 0;
  private lastInteractionPerfSec = 0;
  private totalContentHeight = 0;
  private viewportHeight = 874;

  public reset(lineLayoutYs: number[], viewportHeight: number, totalContentHeight: number): void {
    this.viewportHeight = viewportHeight;
    this.totalContentHeight = totalContentHeight;
    this.activeLineIndex = 0;
    this.lastAnchorLineIndex = 0;
    this.browsing = false;
    this.browseVelocityY = 0;

    const anchorY = viewportHeight * 0.25;
    const baseScroll = lineLayoutYs.length > 0 ? lineLayoutYs[0] - anchorY : 0;
    this.browseOffsetY = baseScroll;

    this.states = lineLayoutYs.map((ly, idx) => {
      const y = ly - baseScroll;
      const dist = Math.abs(idx);
      return {
        y,
        vy: 0,
        targetY: y,
        delayedTargetY: y,
        activateAtSec: 0,
        blur: idx === 0 ? 0 : Math.min(5.5, dist * 1.45),
        opacity: idx === 0 ? 1 : Math.max(0.2, 0.56 - dist * 0.085),
        scale: idx === 0 ? 1.0 : 0.986,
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

  public applyUserScroll(deltaY: number, nowPerfSec: number): void {
    if (!this.browsing) {
      this.browsing = true;
      this.browseVelocityY = 0;
    }
    this.lastInteractionPerfSec = nowPerfSec;
    const minScroll = -this.viewportHeight * 0.22;
    const maxScroll = Math.max(minScroll, this.totalContentHeight - this.viewportHeight * 0.45);
    this.browseOffsetY = Math.max(minScroll, Math.min(maxScroll, this.browseOffsetY + deltaY));
    this.browseVelocityY = deltaY * 5.2;
  }

  public exitBrowsing(targetLineIdx?: number): void {
    this.browsing = false;
    this.browseVelocityY = 0;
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
    config: EngineConfig
  ): void {
    if (this.states.length === 0 || lineLayoutYs.length === 0) return;

    const clampedDt = Math.min(0.05, Math.max(0.0005, dtSec));
    const anchorY = this.viewportHeight * 0.25;

    if (this.browsing && nowPerfSec - this.lastInteractionPerfSec > 4.2) {
      this.browsing = false;
      this.lastAnchorLineIndex = -1;
    }

    const safeActive = Math.max(0, Math.min(lineLayoutYs.length - 1, activeLineIndex));
    const anchorChanged = safeActive !== this.lastAnchorLineIndex;
    this.activeLineIndex = safeActive;

    const focusedScrollY = lineLayoutYs[safeActive] - anchorY;

    if (!this.browsing) {
      this.browseOffsetY = focusedScrollY;
    } else if (Math.abs(this.browseVelocityY) > 0.25) {
      const minScroll = -this.viewportHeight * 0.22;
      const maxScroll = Math.max(minScroll, this.totalContentHeight - this.viewportHeight * 0.45);
      this.browseOffsetY = Math.max(
        minScroll,
        Math.min(maxScroll, this.browseOffsetY + this.browseVelocityY * clampedDt)
      );
      this.browseVelocityY *= Math.exp(-9.0 * clampedDt);
    }

    const cascadeDelaySec = config.lineCascadeDelayMs * 0.001;
    const k = config.springStiffness;
    // Enforce smooth near-critical damping floor while respecting user tuning
    const c = config.springDamping;

    for (let i = 0; i < this.states.length; i++) {
      const st = this.states[i];
      const desiredY = this.browsing
        ? lineLayoutYs[i] - this.browseOffsetY
        : lineLayoutYs[i] - focusedScrollY;

      st.targetY = desiredY;

      if (this.browsing) {
        st.delayedTargetY = desiredY;
        st.activateAtSec = nowPerfSec;
      } else if (anchorChanged) {
        const dist = Math.abs(i - safeActive);
        st.activateAtSec = nowPerfSec + Math.min(dist, 9) * cascadeDelaySec;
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

    // Browse mode uses tight critical damping for direct finger/wheel tracking
    const browseK = Math.max(k * 1.6, 280);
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

      // Snap tiny sub-0.001px drift velocity to zero only when practically motionless
      if (Math.abs(st.delayedTargetY - st.y) < 0.002 && Math.abs(st.vy) < 0.01) {
        st.y = st.delayedTargetY;
        st.vy = 0;
      }

      const lineDist = Math.abs(i - safeActive);
      const isPast = i < safeActive;

      let targetBlur = 0;
      let targetOpacity = 1.0;
      let targetScale = 1.0;

      if (this.browsing) {
        targetBlur = 0;
        targetOpacity = i === safeActive ? 1.0 : 0.74;
        targetScale = 1.0;
      } else if (lineDist === 0) {
        targetBlur = 0;
        targetOpacity = 1.0;
        targetScale = 1.0;
      } else {
        const normDist = Math.min(1, Math.pow(lineDist / 4.2, 0.88));
        targetBlur = config.maxDofBlurPx * normDist;
        targetOpacity = isPast
          ? Math.max(0.16, 0.42 - lineDist * 0.08)
          : Math.max(0.22, 0.56 - lineDist * 0.085);
        targetScale = Math.max(0.955, 1.0 - lineDist * 0.011);
      }

      const blurLerp = 1 - Math.exp(-(this.browsing ? 14 : 7.5) * clampedDt);
      const opLerp = 1 - Math.exp(-9.0 * clampedDt);
      st.blur += (targetBlur - st.blur) * blurLerp;
      st.opacity += (targetOpacity - st.opacity) * opLerp;
      st.scale += (targetScale - st.scale) * opLerp;
    }
  }
}
