import type { Database } from '../types';

/**
 * v032 — correct two shoulder-press photos whose posture contradicts the
 * exercise name (user report + image audit 2026-08-23).
 *
 * The v028 curation paired these by name similarity without opening the
 * pictures. Verified by eye this time:
 *
 *   站姿槓鈴肩推      `Barbell_Shoulder_Press`          → man SEATED on a bench
 *                                                          inside a rack. Wrong.
 *   啞鈴單側坐姿肩推  `Dumbbell_One-Arm_Shoulder_Press` → man STANDING. Wrong.
 *
 * Fixes:
 *   - 站姿槓鈴肩推 → `Standing_Military_Press`, a genuinely standing barbell
 *     overhead press that is already bundled. It is also used by 站姿軍事推舉;
 *     the two names describe the same lift, so sharing the photo is honest.
 *   - 啞鈴單側坐姿肩推 → NULL (placeholder card). The bundled set has no seated
 *     one-arm dumbbell press, and a standing photo on a 坐姿 card is worse than
 *     no photo (user's call, 2026-08-23).
 *
 * A delta UPDATE rather than a `build_seed.py` re-run — the seed files are
 * generated and carry a do-not-hand-edit header. `curated-master.json` is
 * corrected in the same commit so a future regeneration keeps these choices.
 *
 * Scoped by id AND by the old value, so this is a no-op once corrected and
 * cannot clobber a later curation pass that changed these photos again.
 */

const STANDING_BARBELL_PRESS = '00000000-0000-4000-8000-00000000004b';
const SEATED_ONE_ARM_DB_PRESS = '00000000-0000-4000-8000-0000000000ee';

export async function v032_fix_shoulder_press_photos(db: Database): Promise<void> {
  await db.runAsync(
    `UPDATE exercise SET media_path = ?
      WHERE id = ? AND media_path = ?`,
    'Standing_Military_Press',
    STANDING_BARBELL_PRESS,
    'Barbell_Shoulder_Press'
  );
  await db.runAsync(
    `UPDATE exercise SET media_path = NULL
      WHERE id = ? AND media_path = ?`,
    SEATED_ONE_ARM_DB_PRESS,
    'Dumbbell_One-Arm_Shoulder_Press'
  );
}
