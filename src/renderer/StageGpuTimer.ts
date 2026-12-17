import { recordStageSample } from '../core/stagePerformance';

interface DisjointTimerQuery {
  TIME_ELAPSED_EXT: number;
  GPU_DISJOINT_EXT: number;
}

// Poll at most four times a second and leave at most one query in flight.
// QUERY_RESULT is requested only when available, so rendering never waits for it.
export class StageGpuTimer {
  private extension: DisjointTimerQuery | null | undefined;
  private pending: WebGLQuery | null = null;
  private nextProbeSec = -Infinity;

  begin(gl: WebGL2RenderingContext, nowSec: number): boolean {
    if (nowSec < this.nextProbeSec) return false;
    this.nextProbeSec = nowSec + 0.25;
    if (this.extension === undefined) {
      this.extension = gl.getExtension('EXT_disjoint_timer_query_webgl2') as DisjointTimerQuery | null;
    }
    if (!this.extension || gl.isContextLost()) return false;

    if (gl.getParameter(this.extension.GPU_DISJOINT_EXT)) {
      this.clear(gl);
      this.nextProbeSec = nowSec + 1;
      return false;
    }

    if (this.pending) {
      if (!gl.getQueryParameter(this.pending, gl.QUERY_RESULT_AVAILABLE)) return false;
      const nanoseconds: number = gl.getQueryParameter(this.pending, gl.QUERY_RESULT);
      recordStageSample('gpu.frame', nanoseconds / 1e6, 'ms');
      gl.deleteQuery(this.pending);
      this.pending = null;
    }

    const query = gl.createQuery();
    if (!query) return false;
    gl.beginQuery(this.extension.TIME_ELAPSED_EXT, query);
    this.pending = query;
    this.nextProbeSec = nowSec + 1;
    return true;
  }

  end(gl: WebGL2RenderingContext): void {
    if (this.extension) gl.endQuery(this.extension.TIME_ELAPSED_EXT);
  }

  clear(gl: WebGL2RenderingContext): void {
    if (this.pending) gl.deleteQuery(this.pending);
    this.pending = null;
    this.nextProbeSec = -Infinity;
  }
}
