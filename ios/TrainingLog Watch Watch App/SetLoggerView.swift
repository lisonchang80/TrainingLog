//
//  SetLoggerView.swift
//  TrainingLog Watch
//
//  Slice 13d D11 Phase A — root view that replaces
//  `PickerSetLoggerPlaceholderView` after start-from-watch
//  succeeds. Per ADR-0019 § Slice 13d D11 spec + D10 in-session
//  shell spec.
//
//  D10 spec (frozen 0f4a6e0) defines a 3-page TabView shell:
//    page 1 (left)  — 音樂 (native NowPlayingView — system Now Playing)
//    page 2 (center) — Session card list (this is where D11 lives)
//    page 3 (right) — 完成頁 (D14, frozen 9d522e7)
//  per spec lines 1575-1576: 「Pages: 音樂 ← session card → 完成頁」.
//
//  Phase A scope: TabView shell + ExerciseCard list rendering only.
//  All interactions (Phase B+), HK lifecycle hooks (Phase H), and
//  D14 完成頁 content (separate slice) are out of scope.
//
//  watchOS `.tabViewStyle(.page)` provides horizontal page paging
//  with a dot indicator — matches D8 line 1573 swipe semantics. The
//  swipe-to-page gating against `{}` Active rows lands in Phase F.
//

import SwiftUI
import WatchKit  // NowPlayingView — system Now Playing surface (watchOS 7+)

// MARK: - Superset folding (shared by SetLoggerView.resolveRestTarget +
//         SessionCardListPage.cardUnits — file-level so both structs reach it)

/// Two exercises form a superset pair when they share a non-nil
/// `reusableSupersetId` OR are exercise-level parent-linked
/// (`b.parentId == a.sessionExerciseId`, either direction). The parent_id fallback
/// mirrors the iPhone (`groupClusterSides`) so a superset still folds into one card
/// after its reusable-superset LIBRARY entity is deleted (which NULLs
/// `reusableSupersetId` but leaves the session's `parent_id` intact). SAFE vs
/// dropsets: dropsets link at the SET level (`parentSetId`), never at exercise
/// `parentId` (`sessionRepository`: A parent_id=null / B parent_id=A.id). In the
/// Stage1/template path `parentId` is a template id that never equals a session
/// `sessionExerciseId`, so this fallback is inert there — RS id covers it.
fileprivate func isSupersetPair(
    _ a: SessionSnapshotExercise, _ b: SessionSnapshotExercise
) -> Bool {
    if let rs = a.reusableSupersetId, !rs.isEmpty, b.reusableSupersetId == rs {
        return true
    }
    return b.parentId == a.sessionExerciseId || a.parentId == b.sessionExerciseId
}

/// The [A, B] members (sorted by `ordering`, A = lower) of the superset that
/// `owner` belongs to — by shared RS id, else exercise-level parent_id. nil for a
/// solo exercise. Used by `resolveRestTarget` to pin rest to the A side.
fileprivate func supersetMembers(
    of owner: SessionSnapshotExercise, in exercises: [SessionSnapshotExercise]
) -> [SessionSnapshotExercise]? {
    if let rs = owner.reusableSupersetId, !rs.isEmpty {
        let m = exercises.filter { $0.reusableSupersetId == rs }
        if m.count >= 2 { return m.sorted { $0.ordering < $1.ordering } }
    }
    if let partner = exercises.first(where: {
        $0.sessionExerciseId != owner.sessionExerciseId && isSupersetPair(owner, $0)
    }) {
        return [owner, partner].sorted { $0.ordering < $1.ordering }
    }
    return nil
}

struct SetLoggerView: View {
    /// SessionSnapshot received from iPhone via start-from-watch
    /// reply. Phase A ignores the snapshot's content and renders
    /// the mock data instead. Phase B reads it directly.
    let snapshot: SessionSnapshot

    /// 2026-05-29 deep-night smoke polish (Issue 1 fix):
    /// When the session terminates (either Watch [完成] success or
    /// iPhone-led end-session via coordinator.$lastIncomingEnd),
    /// we want to pop ALL THE WAY back to PickerRootView root —
    /// not just one level (which is what `Environment.dismiss` does
    /// inside a NavigationStack; user observed "回到強度" sheet
    /// instead of root).
    ///
    /// ADR-0028 — when this session was CAST from the iPhone (投影 Watch), the
    /// iPhone-seeded edit-token epoch. nil ⇒ a Watch-LED (or preview) session →
    /// no lock (UNPAIRED, edits never gated, INV-4 cast-only). Non-nil ⇒ mount
    /// LOCKED at this epoch (the iPhone holds the token; 發起方初握) and show the
    /// lock overlay until the user 解除鎖定 → acquires the token. Declared BEFORE
    /// `onSessionEnd` so the synthesized memberwise init keeps callers that omit
    /// it (Watch-led path) valid (init args must follow declaration order).
    var castEpoch: Int? = nil

    /// Caller (PickerRootView) wires this to `path.removeAll()`.
    /// Optional with `nil` default for #Preview back-compat (preview
    /// instances mount outside a NavigationStack anyway).
    var onSessionEnd: (() -> Void)? = nil

    /// Center-page selection on initial mount. TabView selection
    /// is stored on the view so swipes naturally update it; pre-
    /// setting to 1 means the user lands on the session card list
    /// rather than on the music or finish page.
    @State private var selectedPage: Int = 1

    /// Phase B interaction state. Survives across page swipes —
    /// `{}` Active row + ✓ logged set IDs persist until view
    /// unmount. Per spec the state is per-session, not per-card.
    @StateObject private var interactionState = SessionInteractionState()

    /// D29 — Watch live-mirror producer. Projects `snapshotForRender` over
    /// `interactionState` (logged ✓ + edited weight/reps) and pushes the
    /// merged `SessionSnapshot` to iPhone via
    /// `coordinator.updateLiveMirror` on a 15s debounce + dirty flag
    /// (Q6=a). Configured + driven in `.task` below; force-flushed on the
    /// [完成] keep-path (NOT on discard/abort). See LiveMirrorProducer.swift.
    @StateObject private var liveMirror = LiveMirrorProducer()

    /// ADR-0028 — cast edit-token lock. Owns the per-session lock state machine
    /// + its timers; drives the lock overlay (read-only 鎖定視窗) and, via the
    /// live-mirror producer, the forward-pause / holder-epoch. UNPAIRED (no
    /// `castEpoch`) ⇒ inert (a Watch-led session edits freely). Configured in the
    /// live-mirror `.task` below, BEFORE the producer's initial push so a cast
    /// mount pauses the producer first (no echo of the cast back to the iPhone).
    @StateObject private var editLock = CastEditLock()

    /// point2 live-sync (2026-06-12) — hr/kcal tick producer. Observes
    /// `sessionController.$streamedStats` (D17 delegate stream) via its
    /// own Combine sink, throttles to one emit per 4s (spec 3-5s) and
    /// pushes `hr-tick` / `kcal-tick` envelopes through
    /// `coordinator.sendHrTick/sendKcalTick` (sendMessage-when-reachable
    /// only) so the iPhone in-session 5-tile ❤️/🔥 follow the Watch.
    /// Configured + driven in a `.task` below (same lifetime pattern as
    /// `liveMirror`); display-only on the iPhone side, so no
    /// emitFinal()/abort distinction is needed. See LiveTicksProducer.swift.
    @StateObject private var liveTicks = LiveTicksProducer()

    /// D16 ⚙ settings sheet visibility.
    ///
    /// TODO: D10 in-session shell impl 時、搬到 top bar Row 2 最右
    /// (NEW-Q32 ⚙ icon)、移除這個 toolbar 暫位。
    /// Spec: ADR-0019 § D16 View 1 (line 2238-2252).
    @State private var showSettings: Bool = false

    /// ADR-0030 — Watch 手勢導覽 (Part B). Auto-presented once the FIRST time
    /// any set logger mounts (Watch-led OR iPhone cast). `gesturesGuideSeen`
    /// pins the seen-once flag; `showGesturesGuide` drives the cover;
    /// `gesturesGuideTriggered` guards against a re-fire on re-appear within
    /// the same mount (e.g. returning from the ⚙ settings sheet).
    @AppStorage(WatchOnboardingKey.gesturesSeen) private var gesturesGuideSeen = false
    @State private var showGesturesGuide = false
    @State private var gesturesGuideTriggered = false

    /// Watch rest timer (2026-07-02). `restTimerMode` (⚙ 設定, default .popup)
    /// gates it; when a set is ✓'d we start a full-screen countdown popup.
    /// `restTimerArmed` flips true a beat after mount so the cast-session
    /// ✓-seed (`seedLoggedFromSnapshot`) doesn't false-trigger the popup.
    @StateObject private var restTimer = RestTimerController()
    @AppStorage(WatchSettingsKey.restTimerMode)
    private var restTimerModeRaw = WatchSettingsDefault.restTimerMode
    @State private var restTimerArmed = false

    /// 2026-05-29 deep-night smoke fix (Bug 3 + Bug 4 wire):
    ///   - Bug 3 — subscribe `coordinator.$lastIncomingEnd`; when iPhone
    ///     initiates session end the coordinator publishes the sessionId
    ///     and we pop the nav stack via `\.dismiss` if it matches ours.
    ///   - Bug 4 — FinishPageView's [完成] button now fires
    ///     `coordinator.sendEndToiPhone(sessionId:)` via the `onCommit`
    ///     closure injected below, then the success branch dismisses.
    /// Injected by ContentView via `.environmentObject(watchConn)`.
    @EnvironmentObject private var coordinator: WatchConnectivityCoordinator

    /// 2026-05-29 D11 HK lifecycle wire — needed so this view can call
    /// `sessionController.start()` in `.task` on mount (and the OS keeps
    /// the screen on / shows the active-workout indicator at the top of
    /// the watch face / lets the app keep running when wrist is lowered).
    /// `.end()` is fired from the coordinator's `sendEndToiPhone(...)`
    /// (Watch-led path) and the coordinator's `didReceiveMessage`
    /// end-session handler (iPhone-led path), so the body below
    /// intentionally does NOT call `.end()` directly — both end paths
    /// converge on the coordinator and the coordinator owns HK teardown.
    /// Injected by ContentView via `.environmentObject(session)`.
    @EnvironmentObject private var sessionController: SessionController

    /// Pops the NavigationStack back to PickerRootView. Used by both
    /// the iPhone-led end auto-dismiss path AND the Watch-led [完成]
    /// success path so SetLoggerView always unmounts cleanly after the
    /// session lifecycle terminates.
    @Environment(\.dismiss) private var dismiss

    /// #6 (2026-07-06) — foreground re-entry hook. watchOS won't start a new
    /// HKWorkoutSession from the background, so a cast delivered to a
    /// backgrounded Watch can reach the mount `.task` below with HK unstarted
    /// (raced / cancelled) → "前景後沒錄 HR". Re-invoking the IDEMPOTENT
    /// `sessionController.start()` on every foreground guarantees HK is running
    /// once the user engages the wrist (Q-CORE = A). See `.onChange(of: scenePhase)`.
    @Environment(\.scenePhase) private var scenePhase

    /// D31 (2026-05-29 late) — conflict alert state cache.
    ///
    /// `coordinator.lastReconcile` is a published *event* (the latest
    /// reverse-TUI reply from iPhone); we mirror its `.conflict(...)`
    /// payload into a local @State so the alert presentation is driven
    /// by a stable identity. SwiftUI's `.alert(...presenting:)` needs
    /// a Hashable `item?` whose nil↔non-nil transition is the show/hide
    /// signal; we set it on `.onChange(of: lastReconcile)` and clear it
    /// when the user picks either button.
    ///
    /// Why not bind directly to `coordinator.lastReconcile` — `.created`
    /// + `.unparseable` cases must NOT show the alert; using a local
    /// @State lets us filter to `.conflict` only without leaking the
    /// other cases into the binding.
    @State private var conflictAlert: ConflictAlertState?

    var body: some View {
        // NEW-Q50 D29 smoke fix (2026-05-29): removed inner
        // `NavigationStack { ... }` wrapper. SetLoggerView is mounted as
        // a destination inside `PickerRootView`'s outer NavigationStack
        // (via `.navigationDestination(for: PickerDestination.self)`);
        // wrapping again with a second NavigationStack creates a
        // double-nested navigation context which watchOS handles poorly
        // — the inner stack's mere presence caused the OUTER stack to
        // immediately pop the destination on first appear (validated
        // on Apple Watch Ultra during D29 smoke). The `.toolbar` below
        // still works because it attaches to the ambient nav context
        // provided by the outer stack.
        //
        // D10 in-session shell will replace the toolbar + ⚙ TODO entry
        // with the proper top bar Row 2 layout — see TODO above.
        ZStack(alignment: .bottom) {
                // Page order per user 2026-05-28 polish + spec line 1483
                // 「完成頁（右滑進入）」:
                //   - "右滑" (finger slides right) reveals the page on the
                //     LEFT (lower tag) → 完成頁 must be the lowest tag.
                //   - Music is reached by the opposite swipe direction
                //     (finger slides left) → music is the highest tag.
                //   - Session card sits in the middle as the default landing.
                TabView(selection: $selectedPage) {
                    // Page 0 — 完成頁 (left). Reached via finger right-swipe.
                    // Per ADR-0019 § Slice 13d D14 spec (line 1809-1962).
                    //
                    // 2026-05-29 deep-night smoke fix (Bug 4 wire):
                    //   - `onCommit` — fires the moment user taps [完成],
                    //     synchronously hands off to coordinator.
                    //     `sendEndToiPhone(sessionId:)`. Fire-and-forget
                    //     (no await) — errors surface via
                    //     coordinator.lastOutbound for diagnostic only.
                    //   - `onFinishComplete` — invoked AFTER the 1.5s
                    //     spinner UX finishes; dismisses the nav stack so
                    //     user lands back on PickerRootView (parity with
                    //     iPhone-led end which uses the same `dismiss()`).
                    //   - `onAbort` — D31 wave 2 (2026-05-29 late) wire-in.
                    //     End local HK lifecycle, then fire discard-session
                    //     TUI envelope so iPhone hard-deletes the session
                    //     row (cascades sets / session_exercise /
                    //     achievement_unlock / edit-snapshot in one txn).
                    //     Distinct from onCommit's end-session: end-session
                    //     preserves the row in history, discard-session
                    //     deletes it. User explicit intent: "this session
                    //     never happened".
                    // 2026-06-11 fix — 完成頁 ✓ 組數/動作數不累計：raw
                    // snapshot 的 isLogged 永遠是開場值（✓ 活在
                    // interactionState overlay、要靠 LiveMirror.project
                    // 蓋入 isLogged）。改吃投影後 snapshot —— 與
                    // end-session 推給 iPhone 的最終樹同源，tile 數的
                    // 就是 iPhone 會記錄的內容（含 Watch 端 +1/刪除）。
                    // liveMirror 尚未 configure（.task 前）fallback raw。
                    FinishPageView(
                        snapshot: liveMirror.currentSnapshot() ?? snapshotForRender,
                        onCommit: {
                            let sid = snapshotForRender.sessionId
                            guard !sid.isEmpty else { return }
                            // D29 — flush the latest logged state to iPhone
                            // BEFORE the end-session signal, so end-session
                            // reconcile sees any sub-15s-window edits the
                            // throttled loop hasn't pushed yet. Keep-path
                            // ONLY — never on [放棄]/abort (a late mirror
                            // would re-create a row iPhone is hard-deleting).
                            liveMirror.emitFinal()
                            // E2 (Q1/Q2): carry the final authoritative tree
                            // so iPhone reconciles-by-membership (purges sets/
                            // exercises deleted on the Watch). Conflict-abort
                            // path (L~436) passes no snapshot → finalize-only.
                            let finalSnap = liveMirror.currentSnapshot()
                            Task {
                                await coordinator.sendEndToiPhone(
                                    sessionId: sid,
                                    finalSnapshot: finalSnap
                                )
                            }
                        },
                        // #312 — real HR/kcal tiles: read the live HK
                        // builder (still collecting while the finish
                        // page is visible; ends only after [完成]/[放棄]).
                        liveStats: { sessionController.liveWorkoutStats() },
                        onFinishComplete: {
                            // Issue 1 fix (Watch [完成] success path):
                            // prefer the parent-provided onSessionEnd
                            // closure (PickerRootView wires this to
                            // path.removeAll() — pops ALL the way back
                            // to picker root). Fall back to dismiss()
                            // only when no closure is provided (e.g.
                            // #Preview instances mounted outside a
                            // NavigationStack).
                            if let onSessionEnd {
                                onSessionEnd()
                            } else {
                                dismiss()
                            }
                        },
                        onAbort: {
                            let sid = snapshotForRender.sessionId
                            Task {
                                // End local HK first (state machine
                                // .active → .ended with full
                                // stopActivity + endCollection + discard
                                // chain — see SessionController.swift
                                // 2026-05-29 late-evening fix).
                                await sessionController.end()
                                // Tell iPhone to delete the session row
                                // (silent no-op if iPhone never received
                                // the original start-from-watch yet —
                                // FIFO TUI guarantees start arrives first
                                // so iPhone ends up creating then deleting,
                                // not orphaning).
                                if !sid.isEmpty {
                                    coordinator.sendDiscardToiPhone(sessionId: sid)
                                }
                                // Pop the nav stack all the way back to
                                // PickerRootView (parity with the [完成]
                                // success path).
                                if let onSessionEnd {
                                    onSessionEnd()
                                } else {
                                    dismiss()
                                }
                            }
                        }
                    )
                    .tag(0)

                    // Page 1 — Session card list (D11 main, default landing).
                    SessionCardListPage(
                        snapshot: snapshotForRender,
                        state: interactionState,
                        // #311-A — build the 📊 history pull closure HERE (where
                        // the coordinator lives) and thread it down: the history
                        // sub-page opens inside a card's ⋯ `.sheet`, which does
                        // NOT inherit `@EnvironmentObject`, so capturing the
                        // coordinator in a closure is the way it reaches the view.
                        historyLoad: { exerciseId in
                            await coordinator.requestExerciseHistory(exerciseId: exerciseId)
                        },
                        // Goal 3a — 備註 pull closure built here (where the
                        // coordinator lives) + threaded to the cards' ⋯ `.sheet`.
                        notesLoad: { exerciseId in
                            await coordinator.requestExerciseNotes(exerciseId: exerciseId)
                        },
                        // #312 v2 → D17 (2026-06-12) — HRFrozenPane 改吃
                        // delegate 串流：streamedStats 是 @Published、一變
                        // 就觸發本 view（@EnvironmentObject 持有處）
                        // re-render，新「值」直接下傳（取代 closure +
                        // TimelineView 5s 輪詢）。
                        liveStats: sessionController.streamedStats
                    )
                    .tag(1)

                    // Page 2 — 音樂 (right). Reached via finger left-swipe.
                    // WatchKit's NowPlayingView surfaces the system's CURRENT
                    // Now Playing source (Apple Music / Spotify / Podcasts /
                    // paired-iPhone audio stream) with native transport +
                    // Crown volume. Per ADR-0019 D10 spec「走原生 NowPlaying
                    //（不自己 design）」. Shows the system "not playing" state
                    // when nothing is active — that's native behavior, intended.
                    NowPlayingView()
                        .tag(2)
                }
                .tabViewStyle(.page)

                // Phase C `[]` Active cell-edit overlay. Sits on top of
                // the TabView; only renders when `state.activeCell != nil`.
                // Keypad slides up from bottom; crown shows a centered modal
                // with dim backdrop (per spec line 1422-1446).
                CellEditOverlay(state: interactionState)

                // ADR-0028 — cast edit-token lock overlay (鎖定視窗). The TOPMOST
                // element so its touch-capturing scrim is the single choke point
                // that blocks EVERY edit interaction at once (全互動鎖) — taps,
                // swipes, the ⋯ menu, AND the finish page's [完成] (結束需 holder).
                // The live read-only mirror dims through (Q3); only this card's
                // own buttons are interactive. Shown while LOCKED / REQUESTING /
                // OFFERING (isLockedOut); never for a Watch-led (UNPAIRED) session.
                if editLock.isLockedOut {
                    CastLockOverlayWatch(
                        lock: editLock.state,
                        onUnlock: { editLock.requestUnlock() },
                        onForceTake: { editLock.forceTake() },
                        onKeepLock: { editLock.keepLock() }
                    )
                }
            }
            .animation(.easeInOut(duration: 0.18), value: interactionState.activeCell)
            .animation(.easeInOut(duration: 0.18), value: editLock.isLockedOut)
            .animation(.easeInOut(duration: 0.18), value: editLock.state.requestTimedOut)
            // TODO: D10 — move this toolbar entry into top bar Row 2 最右
            // (NEW-Q32). Once D10 in-session shell lands, the ⚙ icon
            // belongs next to ♥/🔥 on Row 2, not as a nav-bar trailing
            // toolbar item. Remove this `.toolbar { ... }` block then.
            // 2026-05-29 late-evening polish — hide the auto-injected
            // "<" back chevron at top-leading of the nav bar. User
            // reported accidental taps on the back button during an
            // active SetLoggerView session (typically when reaching
            // up to scroll the card list). The session has explicit
            // termination paths ([完成] / [放棄] / iPhone-led end /
            // D31 conflict alert) — all of which call onSessionEnd /
            // dismiss() programmatically — so the back chevron is
            // pure UX hazard.
            .navigationBarBackButtonHidden(true)
            .toolbar {
                // ⚙ belongs ONLY on the center session-card page (selectedPage
                // == 1) per D10 spec (top bar Row 2). This `.toolbar` attaches to
                // the shared nav bar of the whole SetLoggerView, so WITHOUT the
                // page gate the gear bleeds onto the 音樂 (tag 2) and 完成頁
                // (tag 0) pages too — user reported「音樂頁右上角不需要齒輪」
                // (2026-06-29). Also hidden while a cell is in `[]` Active — the
                // 2026-05-31 full-screen keypad owns the screen and the gear must
                // not peek over it. Crown mode hides it too (harmless — you don't
                // reach for settings mid-edit).
                if interactionState.activeCell == nil && selectedPage == 1 {
                    // ADR-0030 — ⓘ re-run the gesture guide (Part B) from inside
                    // 開始訓練. Top-LEADING (no back button here) so it doesn't
                    // crowd the ⚙ top-trailing. Reuses `showGesturesGuide` + the
                    // Part B cover; lets the user re-review the set gestures any
                    // time (the auto-show only fires once).
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showGesturesGuide = true
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.body)
                        }
                        .accessibilityLabel("重新查看手勢說明")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.body)
                        }
                        .accessibilityLabel("設定")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                WatchSettingsView()
            }
            // ADR-0030 — Part B gesture guide, auto-shown once on the first
            // set logger mount. Fires from `.onAppear` (guarded by the
            // seen-once flag + a per-mount latch); dismissal pins the flag.
            .fullScreenCover(isPresented: $showGesturesGuide, onDismiss: {
                // Mark seen on ANY dismissal (last-card CTA or the watchOS ✕),
                // so the gesture guide won't re-nag on the next session.
                gesturesGuideSeen = true
            }) {
                WatchOnboardingView(cards: WatchOnboardingCard.partB) {
                    showGesturesGuide = false
                }
            }
            // Watch rest timer — full-screen countdown popup, driven by
            // RestTimerController; presented when a set is ✓'d (see .onChange
            // below). Separate from the gestures cover above; the two never
            // overlap (gestures shows once on the first mount, before any ✓).
            .fullScreenCover(isPresented: $restTimer.isPresented) {
                RestTimerView(controller: restTimer)
            }
            // Start / cancel the rest timer off ✓ (logged) set changes.
            .onChange(of: interactionState.loggedSetIds) { oldValue, newValue in
                handleLoggedChange(old: oldValue, new: newValue)
            }
            // Arm a beat after mount so the cast-session ✓-seed
            // (seedLoggedFromSnapshot) doesn't false-fire the popup.
            .onAppear {
                guard !restTimerArmed else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    restTimerArmed = true
                }
            }
            .task {
                // ADR-0030 — auto-present the gesture guide once on the first
                // set-logger mount. Deferred via .task + a short sleep: presenting
                // a fullScreenCover synchronously in .onAppear right after the
                // navigation push gets swallowed on watchOS (the cover never
                // shows). The delay lets the push transition settle first.
                guard !gesturesGuideSeen, !gesturesGuideTriggered else { return }
                gesturesGuideTriggered = true
                try? await Task.sleep(nanoseconds: 500_000_000)
                showGesturesGuide = true
            }
            // 2026-05-29 deep-night smoke fix (Bug 3):
            // iPhone-initiated end-session arrives at the coordinator via
            // `didReceiveMessage`; coordinator publishes the sessionId on
            // `$lastIncomingEnd`. When the published id matches OUR
            // session, dismiss the nav stack so user pops back to
            // PickerRootView. Other sessions (e.g. stale broadcast for a
            // previous session) are ignored — guards against accidental
            // pops if the coordinator outlives the SetLogger mount.
            .onChange(of: coordinator.lastIncomingEnd) { _, newSid in
                guard let sid = newSid,
                      sid == snapshotForRender.sessionId else { return }
                // Issue 1 fix (iPhone-led end path): same logic as the
                // Watch [完成] success path above — pop all the way back
                // to picker root via the parent's path-reset closure.
                if let onSessionEnd {
                    onSessionEnd()
                } else {
                    dismiss()
                }
            }
            // 2026-05-29 D11 HK lifecycle wire — start the HKWorkoutSession
            // the moment SetLoggerView mounts. This is what unlocks:
            //   (1) screen stays on indefinitely (vs ~17s auto-sleep)
            //   (2) raise-wrist returns to TrainingLog (vs watch face)
            //   (3) "active workout" icon at the top of the watch face
            //   (4) app keeps running in background (not OS-suspended)
            // Idempotent: SessionController.start() guards on its state
            // machine (.idle/.ended/.failed → start; else no-op), so a
            // re-mount of the view during the same session is a safe
            // no-op. HK auth is requested inline on first start; if user
            // declined the iPhone Watch prompt, state transitions to
            // .failed and the behaviours above silently degrade — we do
            // NOT block the picker→set logger flow on auth (per ADR-0019
            // §Q22 Watch-side fallback).
            //
            // End-side wiring (intentionally not here): both end paths —
            // Watch-led (`coordinator.sendEndToiPhone(...)` invoked by
            // FinishPageView.onCommit above) and iPhone-led (coordinator
            // `didReceiveMessage(end-session)`) — route through the
            // coordinator which calls `sessionController.end()` itself.
            // See WatchConnectivityCoordinator.swift for both call sites.
            .task {
                await sessionController.start()
            }
            // #6 (2026-07-06) — Q-CORE = A (cast = full workout). On every
            // foreground, ensure HK is running: watchOS can't begin a workout
            // from the background, so a cast delivered to a backgrounded Watch
            // may reach here with HK unstarted (the mount `.task` above raced or
            // was cancelled on the background→foreground transition). `start()`
            // is idempotent (no-op while already running), so this cheaply
            // guarantees HR + workout focus the moment the wrist is engaged —
            // and also covers the case where PickerRootView's foreground
            // re-route just mounted this view.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await sessionController.start() }
                }
            }
            // ADR-0028 (2026-07-06) — takeover ends the loser's rest. When THIS
            // side loses the holder role (demoted holder→locked via the peer's
            // 解除鎖定 grant, or a force-take), `isLockedOut` flips false→true.
            // The taker never triggers this (it stays locked→requesting, both
            // isLockedOut=true → no transition). End our running rest countdown so
            // both sides land clean — the stale countdown would otherwise keep
            // ticking under the lock overlay. `skip()` dismisses w/o finish haptic.
            .onChange(of: editLock.isLockedOut) { _, lockedOut in
                if lockedOut { restTimer.skip() }
            }
            // D29 — start the live-mirror producer. Separate .task so its
            // 15s poll loop runs concurrently with (and independently of)
            // the HK lifecycle .task above; both auto-cancel on unmount.
            // configure() binds the immutable base snapshot + the live
            // interaction overlay + the outbound coordinator; run() does
            // the initial full-tree push then the throttled loop.
            .task {
                // 投影 Watch (2026-06-27) — seed the ✓ overlay from the snapshot
                // BEFORE the producer binds its `$loggedSetIds` sink + does its
                // initial full-tree push. A session CAST from the iPhone carries
                // sets already ✓'d; without this they'd render un-checked AND the
                // initial push would echo the empty overlay back, clearing the
                // iPhone's ✓s too. No-op for the Watch-led path (all isLogged
                // false → empty set), so it's safe on every mount.
                interactionState.seedLoggedFromSnapshot(snapshotForRender)
                liveMirror.configure(
                    base: snapshotForRender,
                    interaction: interactionState,
                    coordinator: coordinator
                )
                // Phase C-core (2026-06-26) — route inbound iPhone snapshots
                // into THIS overlay. The producer owns the engine (strong);
                // the coordinator keeps a weak ref, so it auto-nils when this
                // view unmounts (producer @StateObject deallocs).
                coordinator.reverseSyncApply = liveMirror.reverseSyncApply
                // ADR-0028 — bind the edit-lock to the producer (forward-pause +
                // holder-epoch + flush snapshot) + coordinator (sends), register
                // it for inbound lock-* routing, and — for a CAST session — adopt
                // the iPhone-seeded epoch + go LOCKED. This MUST precede the
                // producer's initial force-push (`run()`): castReceived sets the
                // producer's forwardPaused true, so the cast isn't echoed back to
                // the iPhone holder (INV-3).
                editLock.configure(coordinator: coordinator, producer: liveMirror)
                coordinator.editLock = editLock
                if let castEpoch {
                    editLock.castReceived(
                        sessionId: snapshotForRender.sessionId,
                        epoch: castEpoch
                    )
                } else {
                    // Watch-led — this Watch STARTED the session, so it is the
                    // holder. Become HOLDER (epoch ≥ 1) BEFORE run()'s initial
                    // force-push so that push is stamped with our epoch → the
                    // iPhone auto-LOCKS on receipt (手錶啟動訓練 → 手機自動成為
                    // 鎖定). castReceived (cast = locked) and castInitiated
                    // (Watch-led = holder) are mutually exclusive.
                    editLock.castInitiated(sessionId: snapshotForRender.sessionId)
                }
                await liveMirror.run()
            }
            // point2 live-sync (2026-06-12) — start the hr/kcal tick
            // producer. Separate .task (parallel to the live-mirror loop
            // above); auto-cancels on unmount, which is the producer's
            // entire teardown story (ticks are display-only ephemera on
            // the iPhone — nothing to flush or roll back). The Combine
            // sink inside configure() is what observes streamedStats; no
            // view-layer .onChange needed.
            .task {
                liveTicks.configure(
                    sessionId: snapshotForRender.sessionId,
                    controller: sessionController,
                    coordinator: coordinator
                )
                await liveTicks.run()
            }
            // D31 (2026-05-29 late) — conflict alert wire.
            //
            // When iPhone replies start-reconcile with `.conflict(...)`,
            // mirror the payload into local @State so the alert presents.
            // `.created` and `.unparseable` cases never set conflictAlert
            // — the alert stays nil and remains dismissed.
            .onChange(of: coordinator.lastReconcile) { _, newValue in
                guard case let .conflict(local, existing, title, startedAt) = newValue else {
                    return
                }
                conflictAlert = ConflictAlertState(
                    localSessionId: local,
                    existingSessionId: existing,
                    existingTitle: title,
                    existingStartedAt: startedAt
                )
            }
            // D31 conflict resolution sheet — non-dismissible (iOS HIG
            // .alert auto-includes no "X / swipe-to-close" affordance;
            // both buttons are explicit choices, no Cancel role). Per
            // NEW-Q50 Q5 / 2026-05-29 grill:
            //   - 「中止 Watch 保留 iPhone」 (.destructive) — abandon the
            //     local Watch session: end HKWorkoutSession + pop the
            //     nav stack back to picker so user can re-engage with
            //     the existing iPhone session (or whatever's next).
            //     No outbound — iPhone already has its row.
            //   - 「中止 iPhone 保留 Watch」 (.default) — fire start-resolve
            //     fire-and-forget TUI to iPhone so it discards the
            //     losing row; Watch continues training in this SetLogger.
            .alert(
                "iPhone 已有訓練中",
                isPresented: Binding(
                    get: { conflictAlert != nil },
                    set: { if !$0 { conflictAlert = nil } }
                ),
                presenting: conflictAlert
            ) { payload in
                Button("中止 iPhone 保留 Watch") {
                    // D31 wave 2 iter 2 (2026-05-29 late, real-device
                    // smoke ❹(e) fix v2) — two-envelope sequence
                    // WITH explicit delay between them:
                    //   (1) start-resolve → iPhone's
                    //       `addUserInfoListener('discard-session')`
                    //       handler runs `discardSession` (SQL DELETE
                    //       cascade, ~50-200ms transaction).
                    //   (2) 800ms wait — long enough that iPhone's
                    //       discard txn definitely commits before
                    //       resend lands.
                    //   (3) start-from-watch (resend) → iPhone's
                    //       `addUserInfoListener('start-from-watch')`
                    //       handler runs `getActiveSession` → null
                    //       (A' gone) → INSERT B-W ✓.
                    //
                    // iter 1 (without delay) was insufficient — iPhone's
                    // two handlers ran concurrently; the resend's
                    // `getActiveSession` race read A' before discard's
                    // SQL commit landed → conflict reply again →
                    // INSERT never happened. Smoke ❹(e) still failed
                    // (Watch saved data but iPhone had no row).
                    //
                    // 800ms is generous on real device (iPhone 18.7.8
                    // SQLite single-row delete benches < 50ms). User
                    // doesn't perceive lag because alert dismisses
                    // immediately + Watch UI stays on the active
                    // SetLoggerView throughout.
                    let local = payload.localSessionId
                    let existing = payload.existingSessionId
                    coordinator.sendStartResolveToiPhone(
                        localSessionId: local,
                        existingSessionId: existing
                    )
                    conflictAlert = nil
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        await MainActor.run {
                            coordinator.resendStartFromWatch()
                        }
                    }
                }
                Button("中止 Watch 保留 iPhone", role: .destructive) {
                    // 2026-05-29 late-evening real-device smoke fix —
                    // initial implementation called `sessionController.end()`
                    // directly inside the alert button's Task closure; on
                    // real device the HK active-workout icon stayed on
                    // after the alert dismissed (smoke path 1 step 1.4
                    // (3)(4) both ❌). Hypothesis: SwiftUI alert auto-
                    // dismiss interacts poorly with the Task's await
                    // suspension point inside the button closure (the
                    // `await sessionController.end()` resumes after the
                    // alert has torn down and may end up no-op'ing on
                    // a state-machine that races with the still-running
                    // `.task { sessionController.start() }`).
                    //
                    // Fix: route through `coordinator.sendEndToiPhone`,
                    // the SAME code path the [完成] button uses
                    // (FinishPageView.onCommit above). That path is
                    // validated by the D11 HK lifecycle smoke (2026-
                    // 05-29 evening: icon disappears + raise-wrist
                    // returns to watch face). Internally that helper
                    // does `await sessionController.end()` itself + an
                    // additional WC end-session envelope to iPhone with
                    // the local W- sessionId; iPhone's
                    // `finalizeEndAndRoute` for an unknown sessionId is
                    // a defensive no-op (the row was never created
                    // because of conflict), so the WC tail is a
                    // best-effort no-op rather than harmful.
                    let sid = payload.localSessionId
                    Task {
                        await coordinator.sendEndToiPhone(sessionId: sid)
                        conflictAlert = nil
                        if let onSessionEnd {
                            onSessionEnd()
                        } else {
                            dismiss()
                        }
                    }
                }
            } message: { payload in
                Text("「\(payload.existingTitle)」")
            }
    }

    // MARK: - D31 conflict alert state

    /// Hashable mirror of `StartReconcileResult.conflict(...)` so the
    /// SwiftUI `.alert(...presenting:)` modifier can drive presentation
    /// off a stable identity. Pulled out as a top-level struct rather
    /// than nested so the alert closures can reference it cleanly.
    private struct ConflictAlertState: Hashable {
        let localSessionId: String
        let existingSessionId: String
        let existingTitle: String
        let existingStartedAt: Int64
    }

    // Phase A renders the mock when the passed-in snapshot is empty
    // 2026-05-29 late-evening real-device smoke fix —
    // Pre-fix: empty `snapshot.exercises` (e.g. user picked a
    // template with no 動作 yet) fell back to
    // `SetLoggerMockData.mockSnapshot()` which contains hardcoded
    //「推日（A）+ 深蹲」demo data. Same root-cause class as the
    // PickerViewModel.startFromWatch mock fallback (which is also
    // removed) — together they masked real empty-template state
    // behind misleading mock data. See PickerViewModel for the
    // 3-bug cascade detail.
    //
    // Now: render the snapshot verbatim. Empty exercises trigger
    // the「尚無動作 / 請至手機加動作」empty state in
    // SessionCardListPage below, matching the iPhone behavior
    // (which shows the same hint in the idle empty-session card).
    private var snapshotForRender: SessionSnapshot {
        return snapshot
    }

    // MARK: - Rest timer (2026-07-02)

    /// React to ✓ (logged) set changes: start a rest countdown on a fresh ✓,
    /// cancel it when the running set is un-logged. Only in `.popup` mode, only
    /// after arming (skips the cast-session seed). Cluster followers
    /// (`parentSetId != nil`) don't start a timer — ADR-0019 Q2 (C).
    private func handleLoggedChange(old: Set<String>, new: Set<String>) {
        guard restTimerArmed else { return }
        guard (RestTimerMode(rawValue: restTimerModeRaw) ?? .popup) == .popup else { return }

        // Un-log cancel: the running set left the logged set. UNCONDITIONAL —
        // a remote (iPhone-mirrored) un-log should still stop a running Watch
        // timer, so we do NOT filter provenance here.
        let removed = old.subtracting(new)
        if let running = restTimer.runningSetId, removed.contains(running) {
            restTimer.skip()
        }

        // Fresh ✓: start from the newly-added primary. #1 (2026-07-06) — SKIP
        // ids whose ✓ came from a remote apply (`applyRemoteSnapshot`): an
        // iPhone-operator ✓ mirrored onto this Watch must NOT pop the mirror's
        // OWN rest ("rest 兩邊都跳"); rest belongs to whoever performed the set.
        // A Watch-LOCAL ✓ (toggleLogged / superset toggleLoggedPair) clears the
        // remote tag, so it stays and fires normally.
        let added = Set(
            new.subtracting(old)
                .filter { !interactionState.isRemoteLogged(setId: $0) }
        )
        guard !added.isEmpty else { return }
        guard let target = resolveRestTarget(added: added) else {
            return  // all added rows are cluster followers → no timer
        }
        restTimer.start(
            setId: target.setId,
            restSec: target.restSec,
            exerciseName: target.name,
            ordinal: target.ordinal
        )
    }

    /// #2 (2026-07-06) — resolve the ONE rest-timer target for a fresh ✓.
    ///
    /// A SUPERSET pair-✓ (`toggleLoggedPair` logs A.set[i] + B.set[i] together)
    /// is pinned to the A-side (lower `ordering`) restSec + a paired「A + B」
    /// label — matching the iPhone `onToggleClusterCycle` and ADR-0019 Q2.4
    /// (rest off the parent/A; the child's own restSec is ignored). Previously
    /// this took `.first(where: parentSetId==nil)` over an unordered Set, so the
    /// timer's exercise name + duration swung nondeterministically between A and
    /// B — the "超級組 rest 輪跳 AB" bug. A SOLO ✓ keeps the per-exercise
    /// `restOverride ?? base` rest. Cluster followers (`parentSetId != nil`)
    /// never drive a timer (they resolve to nil here → the caller returns).
    private func resolveRestTarget(
        added: Set<String>
    ) -> (setId: String, restSec: Int?, name: String, ordinal: Int)? {
        let exercises = snapshot.exercises + interactionState.addedExercises
        // Index the MERGED sets — the same list ExerciseCard renders
        // (`LiveMirror.mergeSets`), not the raw base sets. A right-swipe ＋ set
        // lives only in the `addedSets` overlay, so indexing `ex.sets` alone
        // dropped it in the `compactMap` below → `primaries` empty → nil → the
        // rest timer never started for an added set. Device smoke 2026-08-23:
        // "手錶只有該動作第 1 組會跳倒數" (set 1 came from the template snapshot,
        // the rest were added on the wrist).
        var mergedByExercise: [String: [SessionSnapshotSet]] = [:]
        var setById: [String: SessionSnapshotSet] = [:]
        var exBySetId: [String: SessionSnapshotExercise] = [:]
        for ex in exercises {
            let merged = LiveMirror.mergeSets(
                base: ex.sets,
                deletedSets: interactionState.deletedSetIds,
                addedSets: interactionState.addedSets,
                kindOverrides: interactionState.setKindOverrides,
                rankOverrides: interactionState.setRankOverrides,
                sessionExerciseId: ex.sessionExerciseId
            )
            mergedByExercise[ex.sessionExerciseId] = merged
            for s in merged {
                setById[s.setId] = s
                exBySetId[s.setId] = ex
            }
        }
        // Candidate primaries (non-follower), in DETERMINISTIC order (ordinal
        // then setId) — never Set-iteration order, which is what made the pick
        // swing between A and B.
        let primaries = added
            .compactMap { setById[$0] }
            .filter { $0.parentSetId == nil }
            .sorted { ($0.ordinal, $0.setId) < ($1.ordinal, $1.setId) }
        guard let firstPrimary = primaries.first else { return nil }
        let ownerEx = exBySetId[firstPrimary.setId]

        // Superset? the owning exercise pairs with a partner by shared RS id OR
        // exercise-level parent_id (the parent_id fallback survives a deleted
        // reusable-superset library entity — mirrors the iPhone + cardUnits).
        if let owner = ownerEx,
           let members = supersetMembers(of: owner, in: exercises),
           members.count >= 2 {
            let aEx = members[0]
            let bEx = members[1]
            // A-side set of THIS cycle: the added primary owned by aEx (else A's
            // first added set — covers an uneven-count cycle where only A logged).
            let aSet =
                primaries.first(where: {
                    exBySetId[$0.setId]?.sessionExerciseId == aEx.sessionExerciseId
                })
                ?? (mergedByExercise[aEx.sessionExerciseId] ?? aEx.sets)
                    .first(where: { added.contains($0.setId) })
                ?? firstPrimary
            return (
                setId: aSet.setId,
                // Pinned to A (parent); ignore B's restSec per ADR-0019 Q2.4.
                restSec: interactionState.restOverride[aEx.sessionExerciseId] ?? aSet.restSec,
                name: "\(aEx.exerciseName) + \(bEx.exerciseName)",
                ordinal: aSet.ordinal
            )
        }

        // Solo — per-exercise restOverride wins over the base set's rest (item 1).
        let seId = ownerEx?.sessionExerciseId ?? ""
        return (
            setId: firstPrimary.setId,
            restSec: interactionState.restOverride[seId] ?? firstPrimary.restSec,
            name: ownerEx?.exerciseName ?? "",
            ordinal: firstPrimary.ordinal
        )
    }
}

// MARK: - Page 1: Session card list (D11 main)

private struct SessionCardListPage: View {
    let snapshot: SessionSnapshot
    @ObservedObject var state: SessionInteractionState

    /// #311-A — 📊 history pull closure, threaded down to each card (see the
    /// instantiation in `SetLoggerView`). Cards forward it to `ExerciseHistoryView`.
    let historyLoad: ExerciseHistoryLoad

    /// Goal 3a — 備註 pull closure, threaded down to each card (mirror
    /// `historyLoad`). Cards forward it to `ExerciseNotesView`.
    let notesLoad: ExerciseNotesLoad

    /// #312 v2 → D17 (2026-06-12) — live builder stats for the
    /// HRFrozenPane top bar (即時 HR + 動態 kcal)。D17 起傳「值」不傳
    /// closure：SetLoggerView（SessionController environment object 持有
    /// 處）在 `streamedStats` @Published 變動時 re-render、把新值傳下來
    /// （HKLiveWorkoutBuilderDelegate ~1Hz 串流取代 5s TimelineView
    /// 輪詢；assign 端有等值閘門、re-render 率＝資料變動率）。
    let liveStats: WorkoutLiveStats

    /// 2026-06-01 — the Digital Crown now drives VERTICAL SCROLL of this
    /// ScrollView (its native behaviour) instead of editing numbers: weight/
    /// reps are keypad-only, which frees the crown to scroll the card list —
    /// including while a set is `{}` Active, where the highPriority horizontal
    /// swipe-reveal still claims left/right drags. The old
    /// `.digitalCrownRotation` cell-edit hijack + the keypad/crown input-mode
    /// toggle were removed (user 2026-06-01: 卷軸上下移動交給轉動表冠、重量
    /// 次數完全依靠鍵盤、齒輪取消切換鍵盤/轉動).
    ///
    /// Phase F: exercises the user hasn't deleted on the Watch. Drives
    /// both the empty-state branch and the card `ForEach` so a deleted
    /// card disappears immediately (and the shrunk tree is what the
    /// live-mirror projection pushes for the E2 end-session purge).
    private var visibleExercises: [SessionSnapshotExercise] {
        // Phase C-core (2026-06-26): union the immutable base with iPhone-added
        // exercises (reverse sync), apply the iPhone display order
        // (`exerciseOrderOverride`; empty ⇒ base order), then drop deleted.
        // Reading the @Published overlays makes the card list re-render the
        // moment an iPhone edit folds in. cardUnits (RS folding) is unchanged —
        // it consumes this list's order.
        let all = snapshot.exercises + state.addedExercises
        let ordered: [SessionSnapshotExercise]
        if state.exerciseOrderOverride.isEmpty {
            ordered = all
        } else {
            let rank = Dictionary(
                state.exerciseOrderOverride.enumerated().map { ($1, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            ordered = all.sorted {
                (rank[$0.sessionExerciseId] ?? Int.max) < (rank[$1.sessionExerciseId] ?? Int.max)
            }
        }
        return ordered.filter { !state.isExerciseDeleted($0.sessionExerciseId) }
    }

    /// D15 — a rendered card is either a solo exercise or a superset PAIR.
    private enum CardUnit: Identifiable {
        case solo(SessionSnapshotExercise)
        case superset(a: SessionSnapshotExercise, b: SessionSnapshotExercise)
        var id: String {
            switch self {
            case .solo(let ex):
                return ex.sessionExerciseId
            case .superset(let a, let b):
                return "ss-\(a.sessionExerciseId)-\(b.sessionExerciseId)"
            }
        }
    }

    /// Fold the visible exercises into card units: two ADJACENT exercises that
    /// share the same non-nil `reusableSupersetId` become one superset card
    /// (a Reusable Superset is a fixed-2 entity exploded into consecutive rows,
    /// per ADR-0018). Grouping by RS id (not parent_id) needs no id remap — the
    /// id is a foreign key copied verbatim through the fat-tree build. A = the
    /// lower-`ordering` side. Everything else renders solo.
    private var cardUnits: [CardUnit] {
        let ex = visibleExercises
        var out: [CardUnit] = []
        var i = 0
        while i < ex.count {
            let cur = ex[i]
            if i + 1 < ex.count, isSupersetPair(cur, ex[i + 1]) {
                let next = ex[i + 1]
                let a = cur.ordering <= next.ordering ? cur : next
                let b = cur.ordering <= next.ordering ? next : cur
                out.append(.superset(a: a, b: b))
                i += 2
            } else {
                out.append(.solo(cur))
                i += 1
            }
        }
        return out
    }

    var body: some View {
        // 2026-06-01 (build7): HR pane pinned ABOVE the scroll list in a VStack
        // — NOT `.safeAreaInset`, which interfered with `proxy.scrollTo` so the
        // auto-scroll landed on the exercise's FIRST row instead of the active
        // set. With the pane outside the ScrollView, scrollTo .top aligns the
        // active set to the ScrollView's top = just under the pane.
        VStack(spacing: 0) {
            // Goal 3b — the HR/time pane, with the long-press note box overlaid
            // on TOP of it (覆蓋時間與心率). The box rides `state.longPressNoteSetId`
            // (set by ReorderableRow when a row goes orange, cleared on release)
            // and only appears when that set actually has a note. `.overlay`
            // (not a ZStack in the VStack) so a 2-line note FLOATS over the first
            // card instead of pushing the list down under the dragging finger.
            HRFrozenPane(stats: liveStats)
                .overlay(alignment: .top) {
                    if let noteSetId = state.longPressNoteSetId,
                       let note = state.notesOverride[noteSetId], !note.isEmpty {
                        LongPressNoteOverlay(note: note)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.12), value: state.longPressNoteSetId)
            ScrollViewReader { proxy in
            ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                // Session header — TWO lines (2026-06-26 Goal 2d):
                //   line 1 = the editable session name (template name); prefer
                //     the iPhone-pushed override (reverse sync, Phase C-core ④)
                //     over the immutable base title. Primary, slightly larger.
                //   line 2 = the immutable「模板 · 計劃 · 強度」identity badge
                //     (`snapshot.subtitle`, built at start, never reverse-synced).
                //     Secondary, smaller. Hidden when nil (planned / minimal /
                //     freestyle). Watch has no title editor → both read-only.
                let displayTitle = state.titleOverride ?? snapshot.title
                let displaySubtitle = snapshot.subtitle ?? ""
                if !displayTitle.isEmpty {
                    Text(displayTitle)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                }
                if !displaySubtitle.isEmpty {
                    Text(displaySubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 4)
                }

                // 2026-05-29 late-evening real-device smoke fix —
                // Empty state when user picks a template with no 動作.
                // Pre-fix: empty exercises array silently rendered as
                // an empty ScrollView (after the mock-fallback removal);
                // user had no signal what to do.
                if visibleExercises.isEmpty {
                    VStack(alignment: .center, spacing: 6) {
                        Image(systemName: "dumbbell")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text("尚無動作")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("請至 iPhone 加動作")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    // Card list (continuous vertical scroll). Phase F: deleted
                    // exercises filtered out (visibleExercises). D15: adjacent
                    // same-RS pairs fold into one SupersetCard (see cardUnits).
                    ForEach(cardUnits) { unit in
                        switch unit {
                        case .solo(let ex):
                            ExerciseCard(exercise: ex, state: state, historyLoad: historyLoad, notesLoad: notesLoad)
                        case .superset(let a, let b):
                            SupersetCard(state: state, exerciseA: a, exerciseB: b, historyLoad: historyLoad, notesLoad: notesLoad)
                        }
                    }
                }

                // Trailing space — also catches "tap 框外" to dismiss
                // `{}` Active OR commit `[]` Active (inline crown).
                // Per spec line 1592: tap 框外 → Idle.
                Color.clear
                    .frame(height: 60)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if state.activeCell != nil {
                            // Commit the in-flight cell edit (live for
                            // crown, latest buffer for keypad if user
                            // tapped outside instead of Done).
                            state.commitActiveCell()
                        } else {
                            state.deactivate()
                        }
                    }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 12)
        }
            // Auto-scroll the freshly `{}` Active set to the top via a DEDICATED
            // per-row anchor (`anchor-<setId>`, placed in
            // ExerciseCard.setRowsSection) — a UNIQUE id that doesn't collide
            // with the ForEach id, so scrollTo reliably lands on the active row
            // (set-id targets hit the exercise's first row instead). Crown
            // scrolls the ScrollView natively (no `.digitalCrownRotation`).
            .onChange(of: state.activeSetId) { _, newId in
                guard let id = newId else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo("anchor-\(id)", anchor: .top)
                }
            }
            }
        }
    }
}

// MARK: - Frozen HR pane (live since #312 v2)

/// Pinned top strip on the session card page showing the live heart-rate
/// readout + 動態 kcal 累計 (user 2026-06-11 拍板：❤️ 最近一筆 HR 樣本 +
/// 🔥 active kcal，動/靜明細看完成頁). Sits ABOVE the ScrollView in a
/// VStack so it stays put while the card list scrolls beneath it, and a
/// freshly-activated set auto-scrolls to just below it (build7 moved it
/// off `.safeAreaInset`, which had broken `proxy.scrollTo`).
///
/// Refresh: D17 (2026-06-12) — pure display struct。值由 SessionController
/// `streamedStats`（`HKLiveWorkoutBuilderDelegate` 串流、樣本級 ~1Hz）經
/// SetLoggerView re-render 下傳，取代原 TimelineView 5s 輪詢（ADR-0019
/// D14 § 2026-06-11 amendment point 5 降階拍板、2026-06-12 翻盤回正）。
/// 無樣本顯 "--"（Simulator / 未授權 / 首樣本 10-60s 延遲）。
private struct HRFrozenPane: View {
    let stats: WorkoutLiveStats

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "heart.fill")
                .font(.caption)
                .foregroundStyle(.red)
            Text(stats.hrLatest.map { "\(Int($0.rounded()))" } ?? "--")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.primary)
            Text("bpm")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Image(systemName: "flame.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(stats.activeKcal.map { "\(Int($0.rounded()))" } ?? "--")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.primary)
            Text("kcal")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

// MARK: - Long-press note overlay (Goal 3b)

/// The per-set note box shown OVER the HR pane while a row is long-pressed
/// (orange / reorder). Opaque so it「直接蓋住時間與心率」(2026-06-26 拍板 3b);
/// it rides the same signal as the orange highlight via
/// `SessionInteractionState.longPressNoteSetId`, so it appears on press and
/// vanishes on release. Display-only — the data is the reverse-synced per-set
/// note (`notesOverride[setId]`); the box never renders when that note is empty.
private struct LongPressNoteOverlay: View {
    let note: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "note.text")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(note)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Opaque black (watchOS screen bg) so the HR readout underneath is fully
        // covered, not see-through; an orange hairline marks the「按住看備註」mode.
        .background(Color.black)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange)
                .frame(height: 1)
        }
    }
}

// MARK: - Cast edit-token lock overlay (ADR-0028 鎖定視窗)

/// The Watch "鎖定視窗" for the cast edit-token lock. SWIFT MIRROR of the iPhone
/// `components/session/cast-lock-overlay.tsx`. Rendered over the in-session
/// content while this side is LOCKED / REQUESTING / OFFERING. A touch-capturing
/// scrim is the single choke point that blocks every edit interaction at once
/// (taps, swipes, ⋯, 結束) — the live read-only mirror dims through; the only
/// interactive control is the card's button. Three states:
///   - locked      → 🔒 iPhone 編輯中 + [解除鎖定]
///   - requesting  → ⏳ 取得編輯權中… + spinner (offering shares this view)
///   - timed out   → 對方沒有回應 + [強制取得控制權] / [保留鎖定]
private struct CastLockOverlayWatch: View {
    let lock: EditLockState
    let onUnlock: () -> Void
    let onForceTake: () -> Void
    let onKeepLock: () -> Void

    private var requesting: Bool {
        lock.status == .requesting || lock.status == .offering
    }

    var body: some View {
        ZStack {
            // Touch-capturing scrim. A hit-testable Color on TOP of the TabView
            // consumes the whole touch sequence → blocks taps AND page swipes
            // underneath; `onTapGesture {}` swallows the tap so nothing falls
            // through. ~0.6 opacity so the read-only mirror still shows through.
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}
            card
                .padding(.horizontal, 12)
        }
    }

    @ViewBuilder
    private var card: some View {
        VStack(spacing: 10) {
            if lock.requestTimedOut {
                Text("對方沒有回應")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("強制取得可能遺失對方最新編輯")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(role: .destructive, action: onForceTake) {
                    Text("強制取得控制權")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button(action: onKeepLock) {
                    Text("保留鎖定")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else if requesting {
                ProgressView()
                Text("取得編輯權中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: "lock.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                Text("iPhone 編輯中")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Button(action: onUnlock) {
                    Text("解除鎖定")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Previews

#Preview("D11 Phase A — full") {
    SetLoggerView(snapshot: SetLoggerMockData.mockSnapshot())
}

#Preview("D11 Phase A — empty snapshot") {
    SetLoggerView(snapshot: SessionSnapshot(
        sessionId: "empty",
        title: "",
        startedAt: 0,
        exercises: []
    ))
}
