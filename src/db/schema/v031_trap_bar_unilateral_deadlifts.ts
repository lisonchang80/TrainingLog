import type { Database } from '../types';

/**
 * v031 — two trap-bar unilateral deadlift variants (user request 2026-08-23).
 *
 * Delta migration rather than a `build_seed.py` re-run: the generated seed
 * files carry a "GENERATED — do not hand-edit" header, and regenerating for
 * two rows would churn 230+ entries. `docs/exercise-media-import/curated-master.json`
 * and the script's `PLACEHOLDER_EN` map are updated in the same commit so a
 * future regeneration folds these in and this migration becomes an idempotent
 * no-op (`INSERT OR IGNORE`).
 *
 * Field choices mirror the existing family (v028):
 *   - 六角槓* → `equipment: '槓鈴'` (the 8-value enum has no trap-bar member;
 *     六角槓划船 / 六角槓硬舉 / 六角槓深蹲 / 六角槓箭步走 all use 槓鈴).
 *   - deadlift variants → `mg-leg`, `load_type: 'loaded'`.
 *   - `media_path: null` → hash-colour placeholder card; the Free Exercise DB
 *     has no photo for either variant.
 *
 * Muscle highlighting follows the closest existing sibling:
 *   - 單腿 (single-leg) mirrors 壺鈴單腿硬舉 — a unilateral hinge, hamstring-led.
 *   - 分腿 (split-stance) mirrors 六角槓硬舉 — the trap bar keeps the quads in it.
 */

const SINGLE_LEG_ID = '00000000-0000-4000-8000-000000000112';
const SPLIT_STANCE_ID = '00000000-0000-4000-8000-000000000113';

interface SeedExercise {
  readonly id: string;
  readonly name: string;
  readonly muscles: ReadonlyArray<{ muscle_id: string; role: 'primary' | 'secondary' }>;
}

const NEW_EXERCISES: readonly SeedExercise[] = [
  {
    id: SINGLE_LEG_ID,
    name: '六角槓單腿硬舉',
    muscles: [
      { muscle_id: 'm-hamstring', role: 'primary' },
      { muscle_id: 'm-upper-glute', role: 'secondary' },
      { muscle_id: 'm-lower-glute', role: 'secondary' },
      { muscle_id: 'm-lower-back', role: 'secondary' },
    ],
  },
  {
    id: SPLIT_STANCE_ID,
    name: '六角槓分腿硬舉',
    muscles: [
      { muscle_id: 'm-quad', role: 'primary' },
      { muscle_id: 'm-upper-glute', role: 'secondary' },
      { muscle_id: 'm-lower-glute', role: 'secondary' },
      { muscle_id: 'm-hamstring', role: 'secondary' },
    ],
  },
];

export async function v031_trap_bar_unilateral_deadlifts(db: Database): Promise<void> {
  for (const ex of NEW_EXERCISES) {
    await db.runAsync(
      `INSERT OR IGNORE INTO exercise
         (id, name, load_type, is_builtin, is_custom, muscle_group_id, equipment, media_path)
       VALUES (?, ?, ?, 1, 0, ?, ?, ?)`,
      ex.id,
      ex.name,
      'loaded',
      'mg-leg',
      '槓鈴',
      null
    );
    for (const link of ex.muscles) {
      await db.runAsync(
        `INSERT OR IGNORE INTO exercise_muscle (exercise_id, muscle_id, role) VALUES (?, ?, ?)`,
        ex.id,
        link.muscle_id,
        link.role
      );
    }
  }
}
