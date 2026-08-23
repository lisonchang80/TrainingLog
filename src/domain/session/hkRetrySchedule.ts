/**
 * Retry schedule for the session detail page's HealthKit reads.
 *
 * Why this exists (device smoke 2026-08-23): a Watch-led 完成 routes the user
 * straight to `/session/[id]`, so both HK reads on that page — the heart-rate
 * sample query and the kcal re-heal — fire at t≈0, when the Watch's samples
 * have NOT yet finished their 1-5 minute cross-device HealthKit sync. Both
 * effects key off `session`, which does not change while the user sits there,
 * so they never ran again and the page stayed at "—" for the whole visit.
 * Re-opening the same session from 歷史 minutes later looked fine, which is
 * exactly the confusing shape the bug report had.
 *
 * The page therefore nudges those effects on a bounded, backing-off schedule
 * until the data lands (or we give up). Kept pure + separate so the policy is
 * jest-testable without a React renderer.
 */

/** Delays between attempts, in order. Spans ~5.5 min — the far end of the
 * 1-5 min window the kcal re-heal note documents. */
export const HK_RETRY_DELAYS_MS: readonly number[] = [
  15_000,
  30_000,
  60_000,
  120_000,
  120_000,
];

export interface HkRetryInput {
  /** How many nudges have already fired (0 = none yet). */
  attempt: number;
  /** Session is finished — an in-progress session has no window to query. */
  isEnded: boolean;
  /** HR samples already loaded (non-empty). */
  hasHrSamples: boolean;
  /** kcal already present on the session row. */
  hasKcal: boolean;
}

/**
 * Delay until the next HK re-read, or `null` when no further attempt should be
 * scheduled — because the session is unfinished, both values already landed,
 * or the schedule is exhausted.
 */
export function nextHkRetryDelayMs(input: HkRetryInput): number | null {
  if (!input.isEnded) return null;
  if (input.hasHrSamples && input.hasKcal) return null;
  if (input.attempt < 0 || input.attempt >= HK_RETRY_DELAYS_MS.length) return null;
  return HK_RETRY_DELAYS_MS[input.attempt];
}
