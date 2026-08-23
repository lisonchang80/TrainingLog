import {
  HK_RETRY_DELAYS_MS,
  nextHkRetryDelayMs,
} from '../../src/domain/session/hkRetrySchedule';

/**
 * Device smoke 2026-08-23: a Watch-led 完成 pushes straight to the session
 * detail page, so its HealthKit reads fire before the Watch's samples have
 * finished the 1-5 min cross-device sync. This schedule is what makes the page
 * look again instead of freezing at "—" until the user re-opens it from 歷史.
 */
describe('nextHkRetryDelayMs', () => {
  const ended = { isEnded: true, hasHrSamples: false, hasKcal: false };

  it('schedules the first look shortly after landing on the page', () => {
    expect(nextHkRetryDelayMs({ ...ended, attempt: 0 })).toBe(HK_RETRY_DELAYS_MS[0]);
  });

  it('backs off across the documented 1-5 min window', () => {
    const delays = HK_RETRY_DELAYS_MS.map((_, i) =>
      nextHkRetryDelayMs({ ...ended, attempt: i })
    );
    expect(delays).toEqual([...HK_RETRY_DELAYS_MS]);
    // Monotonic (non-decreasing) so we look often early and rarely later.
    for (let i = 1; i < delays.length; i++) {
      expect(delays[i]!).toBeGreaterThanOrEqual(delays[i - 1]!);
    }
    // The whole schedule outlasts the 5 min upper bound of the HK sync window.
    const total = HK_RETRY_DELAYS_MS.reduce((a, b) => a + b, 0);
    expect(total).toBeGreaterThanOrEqual(5 * 60_000);
  });

  it('stops once the schedule is exhausted — never polls forever', () => {
    expect(nextHkRetryDelayMs({ ...ended, attempt: HK_RETRY_DELAYS_MS.length })).toBeNull();
    expect(nextHkRetryDelayMs({ ...ended, attempt: 99 })).toBeNull();
  });

  it('stops as soon as BOTH values have landed', () => {
    expect(
      nextHkRetryDelayMs({ attempt: 0, isEnded: true, hasHrSamples: true, hasKcal: true })
    ).toBeNull();
  });

  it('keeps looking while only one of the two has landed', () => {
    expect(
      nextHkRetryDelayMs({ attempt: 0, isEnded: true, hasHrSamples: true, hasKcal: false })
    ).toBe(HK_RETRY_DELAYS_MS[0]);
    expect(
      nextHkRetryDelayMs({ attempt: 0, isEnded: true, hasHrSamples: false, hasKcal: true })
    ).toBe(HK_RETRY_DELAYS_MS[0]);
  });

  it('never schedules for a session still in progress (no window to query)', () => {
    expect(
      nextHkRetryDelayMs({ attempt: 0, isEnded: false, hasHrSamples: false, hasKcal: false })
    ).toBeNull();
  });

  it('ignores a negative attempt rather than indexing off the front', () => {
    expect(nextHkRetryDelayMs({ ...ended, attempt: -1 })).toBeNull();
  });
});
