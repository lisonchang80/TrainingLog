import type { Database } from '../types';

/**
 * v033 — give `session` its own `template_id` instead of only ever deriving it
 * from the session's exercises (user report + root cause 2026-08-23).
 *
 * Symptom: open a template-based session from the calendar, delete the
 * exercises that carried the template link, and the calendar entry flipped to
 * 「空白訓練」 — the session had silently lost its identity.
 *
 * Cause: `session` had no template column at all. Both history queries
 * reconstructed "this session's template" from `session_exercise.template_id`
 * (dominant template: most rows, ties broken by lowest ordering). Delete those
 * rows and the reconstruction finds nothing, so `template_name` came back NULL
 * and `displaySessionTitle` fell through to the freestyle label.
 *
 * The derivation stays as a fallback — a session can still mix exercises from
 * several templates, and rows written before this migration only have that
 * signal. What changes is that a session started FROM a template now records
 * it directly, so removing exercises can no longer erase where it came from.
 *
 * Backfill mirrors the existing ranking EXACTLY (`COUNT(*) DESC,
 * MIN(ordering) ASC`), so no session changes the template it currently
 * displays. Idempotent: the column add is guarded and the backfill only
 * touches rows still NULL.
 */
export async function v033_session_template_id(db: Database): Promise<void> {
  const cols = await db.getAllAsync<{ name: string }>(`PRAGMA table_info(session)`);
  if (!cols.some((c) => c.name === 'template_id')) {
    // No ON DELETE: a deleted template must not delete training history — the
    // same reason `session_exercise.template_id` is a bare reference. A dangling
    // id simply falls back to the derivation, then to 「空白訓練」.
    await db.runAsync(`ALTER TABLE session ADD COLUMN template_id TEXT REFERENCES template(id)`);
  }

  await db.runAsync(
    `UPDATE session
        SET template_id = (
              SELECT se.template_id
                FROM session_exercise se
               WHERE se.session_id = session.id
                 AND se.template_id IS NOT NULL
               GROUP BY se.template_id
               ORDER BY COUNT(*) DESC, MIN(se.ordering) ASC
               LIMIT 1
            )
      WHERE template_id IS NULL`
  );
}
