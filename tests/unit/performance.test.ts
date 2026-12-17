import { afterEach, expect, test, vi } from 'vitest';
import { beginStageMeasure, endStageMeasure, stagePerformance } from '../../src/core/stagePerformance';
import { StageGpuTimer } from '../../src/renderer/StageGpuTimer';

afterEach(() => {
  stagePerformance.enabled = false;
  stagePerformance.clear();
});

test('performance collection is opt-in and clears temporary User Timing entries', () => {
  expect(beginStageMeasure('fixture')).toBeUndefined();
  expect(stagePerformance.snapshot()).toEqual([]);
  stagePerformance.enabled = true;
  const start = beginStageMeasure('fixture');
  endStageMeasure('fixture', start);
  const [sample] = stagePerformance.snapshot();
  expect(sample).toMatchObject({ name: 'fixture', unit: 'ms' });
  expect(sample.value).toBeGreaterThanOrEqual(0);
  expect(performance.getEntriesByName('glow:fixture')).toHaveLength(0);
  expect(performance.getEntriesByName('glow:fixture:start')).toHaveLength(0);
});

test('GPU query reads only available results and discards results across a disjoint event', () => {
  stagePerformance.enabled = true;
  const firstQuery = {};
  let queryAvailable = false;
  let disjoint = false;
  const context = {
    QUERY_RESULT_AVAILABLE: 1,
    QUERY_RESULT: 2,
    getExtension: vi.fn(() => ({ TIME_ELAPSED_EXT: 3, GPU_DISJOINT_EXT: 4 })),
    isContextLost: () => false,
    getParameter: () => disjoint,
    createQuery: vi.fn().mockReturnValueOnce(firstQuery).mockReturnValue({}),
    beginQuery: vi.fn(),
    endQuery: vi.fn(),
    deleteQuery: vi.fn(),
    getQueryParameter: vi.fn((_, parameter) => parameter === 1 ? queryAvailable : 2500000),
  };
  const gl = context as unknown as WebGL2RenderingContext;
  const timer = new StageGpuTimer();
  expect(timer.begin(gl, 0)).toBe(true);
  timer.end(gl);
  expect(timer.begin(gl, 0.5)).toBe(false);
  expect(timer.begin(gl, 1)).toBe(false);
  expect(context.getQueryParameter.mock.calls).toEqual([[firstQuery, gl.QUERY_RESULT_AVAILABLE]]);
  queryAvailable = true;
  expect(timer.begin(gl, 1.25)).toBe(true);
  timer.end(gl);
  expect(stagePerformance.snapshot()).toMatchObject([{ name: 'gpu.frame', value: 2.5, unit: 'ms' }]);
  disjoint = true;
  expect(timer.begin(gl, 2.25)).toBe(false);
  expect(stagePerformance.snapshot()).toHaveLength(1);
  expect(context.getQueryParameter.mock.calls.filter(([, parameter]) => parameter === gl.QUERY_RESULT)).toHaveLength(1);
  expect(context.deleteQuery).toHaveBeenCalledTimes(2);
});
