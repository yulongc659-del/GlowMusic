import { AssertionError } from 'node:assert';
import { test } from 'vitest';

// Fail closed on setup errors and on unexpected passes. Only the assertion
// of the intended behavior is eligible for expected-failure handling.
export function knownBug(name, observe, verify) {
  test(name, async () => {
    const actual = await observe();
    try {
      verify(actual);
    } catch (error) {
      if (!(error instanceof AssertionError)) throw error;
      console.info('EXPECTED FAILURE ' + name + ' — ' + error.message.split('\n')[0]);
      return;
    }
    throw new Error('UNEXPECTED PASS ' + name + '. Promote this case to the green suite.');
  });
}
