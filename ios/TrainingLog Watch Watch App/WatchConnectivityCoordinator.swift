//
//  WatchConnectivityCoordinator.swift
//  TrainingLog Watch
//
//  Slice 13d D7-Swift — Watch ↔ iPhone WC bridge (Watch side).
//  Per ADR-0019 § Slice 13d Amendment Q23 + NEW-Q45 + WC channel #11
//  (`end-session` bidirectional).
//
//  This is the Watch counterpart of:
//    - iPhone outbound: `src/services/watchSessionEnd.ts` (D7-TS,
//      commit cc3307d) — `pushEndToWatch(db, sessionId)` sends
//      `{kind:'end-session', payload:{sessionId, side:'iphone'}}`
//      and awaits `replyHandler` for 5s before reconciling
//      `is_watch_tracked = false`.
//    - iPhone inbound: handler in `app/(tabs)/index.tsx`
//      (D7-TS, same commit) — receives Watch-led `end-session`
//      envelope (side:'watch') and routes through `finalizeEndAndRoute`.
//
//  D7-Swift scope (per 2026-05-27 grill decisions):
//    - ONLY `end-session` channel (bidirectional). `start-from-iphone`
//      inbound + `start-from-watch` outbound deferred to D8 picker UI
//      commit. No payload parsing for any other `kind` — receiver
//      replies `{ok:false, code:"unknown-kind"}` and drops.
//    - Single coordinator class (not bridge + service split like RN
//      side) — Watch only has 1-2 channels to wire, two-layer split
//      would be premature.
//
//  Architecture:
//    - Conforms to `WCSessionDelegate`. Activated on init via
//      `WCSession.default.activate()`.
//    - Holds a `SessionController` reference (the HK lifecycle owner).
//      On inbound `end-session(side:'iphone')` the coordinator invokes
//      `sessionController.end()` on the MainActor + replies ack.
//    - Exposes `sendEndToiPhone(sessionId:)` for Watch-led outbound.
//      Wire format mirrors `src/adapters/watch/payloadSchema.ts`
//      `makeEnvelope('end-session', {sessionId, side:'watch'})`:
//        {
//          "msgId": <UUID>,
//          "ts": <epoch ms>,
//          "kind": "end-session",
//          "payload": {"sessionId": ..., "side": "watch"}
//        }
//    - Idempotent on Watch side via SessionController.State machine
//      (end() returns early when state is .ending/.ended/.idle/.failed).
//      No DB gate needed — Watch has no SQLite. iPhone owns the
//      ended_at gate.
//
//  Observable state (for dev_smoke UI + future debug readout):
//    - `status` — Activation state machine
//    - `lastInbound` — UI string for last received envelope
//    - `lastOutbound` — UI string for last send attempt + ack outcome
//
//  watchOS delegate quirks:
//    - Only `session(_:activationDidCompleteWith:error:)` is required.
//      iOS-only methods (sessionDidBecomeInactive, sessionDidDeactivate)
//      do NOT exist on watchOS — leaving them out is correct.
//

import Foundation
import Combine
import WatchConnectivity

@MainActor
final class WatchConnectivityCoordinator: NSObject, ObservableObject {

    enum Status: Equatable {
        case unsupported
        case inactive
        case activating
        case activated
        case failed(String)
    }

    @Published private(set) var status: Status = .inactive
    @Published private(set) var lastInbound: String = "—"
    @Published private(set) var lastOutbound: String = "—"

    /// NEW-Q50 D30 — most-recent inbound `start-reconcile` envelope
    /// payload from iPhone (delivered via reverse TUI / transferUserInfo).
    /// `nil` until the first reconcile lands. PickerViewModel (D31)
    /// subscribes to drive conflict UI; for D29/D30 MVP we just expose
    /// it for diagnostics (lastInbound also gets a one-line summary).
    @Published private(set) var lastReconcile: StartReconcileResult?

    private let sessionController: SessionController
    private let session: WCSession?

    /// Phase C-core (2026-06-26) — reverse-sync apply engine, injected by
    /// `SetLoggerView`'s `.task` (mirror of how the live-mirror producer is
    /// configured). `nil` until a SetLoggerView mounts; an inbound iPhone
    /// snapshot arriving with no engine bound is dropped (no live session to
    /// apply onto).
    weak var reverseSyncApply: ReverseSyncApply?

    /// ADR-0028 — cast edit-token lock, injected by `SetLoggerView`'s `.task`
    /// (mirror of `reverseSyncApply`). `nil` until a SetLoggerView mounts. The WC
    /// delegate routes inbound lock-* envelopes here (`handleLockEnvelope`) and
    /// feeds the holder epoch on each inbound live-mirror (`noteMirrorEpoch`,
    /// which also gates the reverse-mirror apply). Cast-only — a Watch-led session
    /// keeps the lock UNPAIRED so editing is never gated (INV-4).
    weak var editLock: CastEditLock?

    /// Per-session high-water mark for the iPhone producer's `rev` (Phase
    /// C-core). SEPARATE from any forward counter — the Watch tracks the
    /// iPhone's rev, not its own. Drops stale / duplicate reverse deliveries
    /// (the iPhone dual-fires sendMessage + applicationContext; both land in
    /// `ingestReverseMirror`).
    private var lastAppliedIphoneRev: [String: Int64] = [:]

    init(sessionController: SessionController) {
        self.sessionController = sessionController
        if WCSession.isSupported() {
            self.session = WCSession.default
        } else {
            self.session = nil
        }
        super.init()
        activate()
    }

    private func activate() {
        guard let session else {
            status = .unsupported
            return
        }
        session.delegate = self
        status = .activating
        session.activate()
    }

    // MARK: - Outbound (Watch-led)

    /// Send an `end-session` envelope to iPhone. Mirrors the TS
    /// `makeEnvelope('end-session', {sessionId, side:'watch'})` shape +
    /// `connectivity.sendMessage` semantics (best-effort, never throws).
    ///
    /// Returns when iPhone replies OR errorHandler fires OR the
    /// WC framework times out internally. Updates `lastOutbound` for
    /// UI diagnostics.
    func sendEndToiPhone(sessionId: String, finalSnapshot: SessionSnapshot? = nil) async {
        // 2026-07-04 — WC envelope goes out FIRST, HK teardown second.
        // The old order (end() → sends) held the end-session envelope
        // hostage to `builder.endCollection(at:)`, whose completion can
        // stall indefinitely (observed: paired-sim smoke with degraded
        // sim-HK, HR stuck "--" → envelope NEVER sent → iPhone zombie
        // session; a device-side HK hiccup would eat the user's [完成]
        // the same way). The envelope doesn't depend on teardown state,
        // and its `endedAt` belongs at the [完成] tap anyway (Q4
        // authoritative finish time).
        sendEndEnvelope(sessionId: sessionId, finalSnapshot: finalSnapshot)

        // 2026-05-29 D11 HK lifecycle wire — Watch-led end path must
        // ALSO tear down the local HKWorkoutSession, otherwise the
        // workout-active state stays on the OS side after the user
        // taps [完成] → watch face still shows the active-workout
        // indicator, screen stays awake forever, app never gets
        // suspended. The symmetric iPhone-led end path already does
        // this in `session(_:didReceiveMessage:replyHandler:)` for
        // kind="end-session" (line ~586). Runs UNCONDITIONALLY — even
        // when the WC guards inside sendEndEnvelope bailed (iPhone
        // unreachable / empty sessionId), the user pressed [完成] so
        // local HK lifecycle must terminate regardless. end() is
        // idempotent (returns early when state is .idle/.ending/
        // .ended/.failed) so a duplicate call from a subsequent
        // iPhone-led broadcast is a safe no-op.
        await sessionController.end()
    }

    /// The WC half of a Watch-led end — envelope build + dual-lane send
    /// (transferUserInfo durable backstop + sendMessage fast lane).
    /// Split from `sendEndToiPhone` (2026-07-04) so the sends can never
    /// be blocked behind HK teardown.
    private func sendEndEnvelope(sessionId: String, finalSnapshot: SessionSnapshot?) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "skip: not activated"
            return
        }
        guard !sessionId.isEmpty else {
            lastOutbound = "skip: empty sessionId"
            return
        }
        // E1 fix (Q2): the old `guard session.isReachable { return }` early
        // exit is GONE — that hard gate WAS the zombie-session bug (a
        // Watch-led end fired while iPhone unreachable was simply dropped).
        // We now ALWAYS queue via transferUserInfo below + additionally
        // sendMessage when reachable.

        // E1 (Q4): authoritative finish timestamp from the Watch's clock,
        // stamped NOW (≈ the [完成] tap). watchOS is arm64_32 so Swift `Int`
        // is 32-bit; epoch ms (~1.78e12 in 2026) overflows → use Int64.
        let endedAt = Int64(Date().timeIntervalSince1970 * 1000)
        var payload: [String: Any] = [
            "sessionId": sessionId,
            "side": "watch",
            "endedAt": endedAt,
        ]
        // E2 (Q1/Q2): carry the final authoritative tree so iPhone can
        // reconcile-by-membership (purge the rows deleted on the Watch).
        // Omitted on the conflict-abort path (finalSnapshot nil) → iPhone
        // finalize-only. Encoding omits nil optionals (plist has no NSNull);
        // iPhone parseLiveMirrorSnapshot normalises absent → null.
        if let finalSnapshot, let snapDict = snapshotToWireDict(finalSnapshot) {
            payload["snapshot"] = snapDict
        }
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": endedAt,
            "kind": "end-session",
            "payload": payload,
        ]

        // Fire-and-forget (replyHandler: nil) — but with WCError 7016 swallowed.
        //
        // Why not 3-arg sendMessage with replyHandler?
        // `react-native-watch-connectivity` (iPhone JS side) defines BOTH
        // `session:didReceiveMessage:` AND `session:didReceiveMessage:replyHandler:`
        // delegate methods on the iPhone side. Apple's WC framework always
        // dispatches to the reply-variant when both exist, regardless of
        // what the sender (Watch) specified for replyHandler. The library
        // stores the framework-supplied replyHandler in an NSCache + dispatches
        // the message to JS with an injected `id` field, and requires JS to
        // call its `replyToMessageWithId` API to invoke the stored block.
        // Our D7-TS handler (`addMessageListener('end-session', …)` in
        // app/(tabs)/index.tsx) does NOT call that — so iOS times out the
        // reply after ~5s and fires our errorHandler with
        // `WCErrorCodeMessageReplyTimedOut` (code 7016) even though the
        // message was successfully delivered + processed by iPhone JS.
        //
        // Treatment: detect 7016 specifically and display "sent (no-ack)"
        // instead of "err: …" so the UI reflects what actually happened.
        // Real transport errors (other WCError codes / NSURLError) still
        // surface as "err: …". (Validated 2026-05-27 night real-device smoke.)
        //
        // ADR-0019 § Q23 / NEW-Q45: Watch→iPhone direction is
        // notification-shaped — iPhone reconciles its own state via
        // `finalizeEndAndRoute`'s idempotent gate (DB read of ended_at),
        // so Watch doesn't strictly need an ack to complete the flow.
        // The iPhone→Watch direction (D7-TS `pushEndToWatch`) keeps the
        // ack pattern because the Watch Coordinator DOES call replyHandler
        // synchronously and iPhone uses the ack to flip is_watch_tracked.
        // E1 (Q2 dual-fire): ALWAYS queue via transferUserInfo (OS-backed,
        // delivered when iPhone next activates — the backstop that fixes the
        // zombie session when iPhone is unreachable at end time). The iPhone
        // dedupes the dual delivery via finalizeEndAndRoute's ended_at gate
        // (end is terminal + idempotent — no divergence risk, unlike E4's
        // start dual-listener).
        session.transferUserInfo(envelope)

        guard session.isReachable else {
            lastOutbound = "end queued (tui) sess=\(prefix8(sessionId))"
            return
        }
        // Reachable → ALSO sendMessage for instant delivery. (7016 reply
        // timeout is expected + swallowed: the iPhone JS handler doesn't
        // call replyToMessageWithId, so iOS times out the reply ~5s after a
        // SUCCESSFUL delivery — surface "no-ack", not an error.)
        session.sendMessage(
            envelope,
            replyHandler: nil,
            errorHandler: { [weak self] error in
                Task { @MainActor [weak self] in
                    let nsError = error as NSError
                    let isReplyTimeout =
                        nsError.domain == WCErrorDomain
                        && nsError.code == WCError.Code.messageReplyTimedOut.rawValue
                    self?.lastOutbound =
                        isReplyTimeout
                        ? "end sent sess=\(self?.prefix8(sessionId) ?? "?") (msg+tui, no-ack)"
                        : "end err: \(error.localizedDescription)"
                }
            }
        )
        lastOutbound = "end sent (msg+tui) sess=\(prefix8(sessionId))"
    }

    /// Encode a `SessionSnapshot` to a plist-safe `[String: Any]` for WC
    /// transport. `JSONEncoder` OMITS nil optionals (NSNull is not a plist
    /// type), so per-set nullable fields travel ABSENT; the iPhone
    /// `parseLiveMirrorSnapshot` normalises absent → null. Returns nil on
    /// encode/cast failure. Shared by the live-mirror push (D29) + the
    /// end-session envelope (E2).
    private func snapshotToWireDict(_ snapshot: SessionSnapshot) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(snapshot) else { return nil }
        let obj = try? JSONSerialization.jsonObject(with: data)
        return obj as? [String: Any]
    }

    private nonisolated func prefix8(_ s: String) -> String {
        return String(s.prefix(8))
    }

    // MARK: - Outbound: live mirror (D29 — Q6=a)

    /// Push the current session snapshot to iPhone — DUAL-FIRE (sync fast
    /// lane, 2026-06-01). Called by `LiveMirrorProducer` on a 0.5s coalesce +
    /// immediate emit-on-mutation.
    ///
    /// Two channels, same `dict`:
    ///   1. `sendMessage` (when `isReachable`) — the INSTANT, FIFO-ordered
    ///      <1s foreground channel. This is what makes the live mirror
    ///      actually live: every intermediate dropset-edit state arrives in
    ///      order (no coalescing-induced skipped structural step). Wrapped as
    ///      a `{kind:"live-mirror", payload:dict}` envelope so the iPhone
    ///      `addMessageListener("live-mirror")` routes it to the same
    ///      rev-guarded `onLiveMirror`.
    ///   2. `updateApplicationContext` (always) — the BACKSTOP. Latest-state-
    ///      replace, no FIFO, OS-paced delivery, does NOT require isReachable
    ///      (survives iPhone-backgrounded). NOT a <1s channel on its own —
    ///      riding it ALONE was the "又慢、又亂、時有時無（尤其遞減組）"
    ///      regression this method fixes.
    ///
    /// The iPhone keeps a per-session `rev` high-water mark and drops any
    /// inbound whose `rev <= lastApplied`, so the late backstop can never
    /// clobber a fresher fast-lane delivery (and dual-delivery of the same
    /// emit is a safe no-op). Both paths best-effort + never throw fatally —
    /// `end-session` reconcile remains the correctness backstop.
    ///
    /// Plist constraint: the dict must be plist-serialisable and `NSNull` is
    /// not a plist type. `JSONEncoder` OMITS nil optionals, so per-set
    /// nullable fields (and an absent `rev`/`originator`) travel ABSENT; the
    /// iPhone `parseLiveMirrorSnapshot` normalises absent → null. Encoding
    /// uses the `SessionSnapshot` CodingKeys (snake_case rest_sec/set_kind/
    /// is_logged), matching the iPhone wire contract exactly.
    func updateLiveMirror(_ snapshot: SessionSnapshot, epoch: Int = 0) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "live-mirror skip: not activated"
            return
        }
        guard var dict = snapshotToWireDict(snapshot) else {
            lastOutbound = "live-mirror skip: encode failed"
            return
        }
        // ADR-0028 — stamp the holder's token epoch (sibling key of the snapshot
        // fields, mirroring iphoneLiveMirrorProducer's `LiveMirrorPayload.epoch`).
        // Omit when 0/unpaired so a non-cast (Watch-led) session keeps the
        // pre-lock byte-compat wire shape. The iPhone's lock machine reads it via
        // `noteMirrorEpoch` to arbitrate (apply ==, demote >, drop <).
        if epoch > 0 { dict["epoch"] = epoch }

        // Backstop — applicationContext (always, latest-state-replace).
        var status = "ctx"
        do {
            try session.updateApplicationContext(dict)
        } catch {
            status = "ctx-err(\(error.localizedDescription))"
        }

        // Fast lane — sendMessage when reachable (instant + ordered).
        if session.isReachable {
            let envelope: [String: Any] = [
                "msgId": UUID().uuidString,
                "ts": Int64(Date().timeIntervalSince1970 * 1000),
                "kind": "live-mirror",
                "payload": dict,
            ]
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "live-mirror msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            status = status == "ctx" ? "ctx+msg" : "\(status)+msg"
        }

        let revStr = snapshot.rev.map(String.init) ?? "nil"
        lastOutbound =
            "live-mirror \(status) sess=\(prefix8(snapshot.sessionId)) "
            + "ex=\(snapshot.exercises.count) rev=\(revStr)"
    }

    // MARK: - Outbound: hr-tick / kcal-tick (point2 live-sync, 2026-06-12)
    //
    // Q4 channels #9/#10 — the Watch's 3-5s-throttled live readings for
    // the iPhone in-session 5-tile panel's ❤️/🔥 tiles. Producer side is
    // `LiveTicksProducer` (observes SessionController.streamedStats, D17);
    // iPhone receiver is `watchLiveTicksReceiver.ts` (display-only React
    // state, per-metric envelope-ts high-water mark).
    //
    // Transport: `sendMessage`-when-reachable ONLY — deliberately NOT the
    // live-mirror dual-fire:
    //   - NO `updateApplicationContext`: that single latest-state slot is
    //     owned by the live-mirror raw SessionSnapshot backstop (2026-06-01
    //     sync fast lane); an envelope-shaped tick pushed there would
    //     clobber the structural backstop AND land in `onLiveMirror` as a
    //     bad payload.
    //   - NO `transferUserInfo`: per the live-kind rule (skill
    //     wc-add-envelope-kind) a durable FIFO queue replaying stale HR
    //     ticks minutes later is strictly worse than dropping them — a
    //     missed tick self-heals on the next 3-5s emit.
    //
    // Returns whether the envelope was actually handed to sendMessage so
    // the producer can keep its per-metric dirty flag on a drop (and
    // re-send the latest value once the iPhone is reachable again).

    /// Send the latest HR reading. `bpm` travels as Double; the iPhone
    /// tile formatter rounds for display.
    @discardableResult
    func sendHrTick(sessionId: String, bpm: Double, sampleTs: Int64) -> Bool {
        return sendLiveTick(
            kind: "hr-tick",
            sessionId: sessionId,
            payload: [
                "sessionId": sessionId,
                "bpm": bpm,
                "sampleTs": sampleTs,
            ]
        )
    }

    /// Send the cumulative ACTIVE kcal since session start (latest-wins;
    /// the iPhone replaces, never sums).
    @discardableResult
    func sendKcalTick(sessionId: String, kcal: Double, sampleTs: Int64) -> Bool {
        return sendLiveTick(
            kind: "kcal-tick",
            sessionId: sessionId,
            payload: [
                "sessionId": sessionId,
                "kcal": kcal,
                "sampleTs": sampleTs,
            ]
        )
    }

    /// Shared tick send. All payload values are non-nil plist types by
    /// construction (String / Double / Int64) — no NSNull hazard. The
    /// envelope `ts` is the receiver's per-metric ordering key.
    private func sendLiveTick(
        kind: String,
        sessionId: String,
        payload: [String: Any]
    ) -> Bool {
        guard let session, session.activationState == .activated else {
            lastOutbound = "\(kind) skip: not activated"
            return false
        }
        guard !sessionId.isEmpty else {
            lastOutbound = "\(kind) skip: empty sessionId"
            return false
        }
        // sendMessage-only transport — unreachable means DROP (producer
        // keeps the metric dirty and retries next window).
        guard session.isReachable else {
            lastOutbound = "\(kind) skip: unreachable"
            return false
        }
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": kind,
            "payload": payload,
        ]
        session.sendMessage(
            envelope,
            replyHandler: nil,
            errorHandler: { [weak self] err in
                Task { @MainActor [weak self] in
                    let ns = err as NSError
                    self?.lastOutbound =
                        "\(kind) msg ERR code=\(ns.code) \(err.localizedDescription)"
                }
            }
        )
        lastOutbound = "\(kind) sent sess=\(prefix8(sessionId))"
        return true
    }

    // MARK: - Outbound: handshake (Stage 1, D8 Phase 2)
    //
    // Sends the WC channel #0 `handshake` envelope (per ADR-0019
    // NEW-Q44 two-stage handshake) and awaits iPhone's reply via
    // `sendMessage(_:replyHandler:errorHandler:)`. The reply payload
    // matches `Stage1ReplyPayload` from `src/adapters/watch/handshake.ts`.
    //
    // Race-resistance: a new requestId is minted per call and the
    // returned reply's `requestId` is checked before resolving — late
    // replies for a previous request are dropped.
    //
    // Returns nil on:
    //   - WC not activated / not reachable / not supported
    //   - 5s framework timeout (errorHandler path)
    //   - Reply shape doesn't decode into `Stage1Reply`
    //   - Reply's requestId doesn't match the one we sent

    // MARK: - Outbound: start-from-watch (D8 Phase 3)
    //
    // Sends the WC channel #1 `start-from-watch` envelope (per
    // ADR-0019 § Slice 13d Amendment Q42 / NEW-Q42) carrying the
    // user's 3-tuple selection. iPhone's `onStartFromWatch`
    // orchestrator (D9 wire-in, d7edadd) creates the session row,
    // flips `is_watch_tracked=true`, and replies with the full
    // SessionSnapshot.
    //
    // Phase 3 scope: just wire the WC mechanics + parse the reply.
    // HK lifecycle (SessionController.start()) is intentionally NOT
    // triggered here — D11 set logger owns HK timing.

    /// NEW-Q50 D29 — Watch standalone offline-first send. Replaced the
    /// legacy sendMessage + replyHandler start path (`sendStartFromWatch`,
    /// deleted 2026-06-12 — it was dead code with two latent mines:
    /// NSNull payload fields → WCError 7010 reject, and a bare
    /// continuation with no watchdog → forever-await on a killed iPhone).
    ///
    /// Differences vs legacy:
    ///   - Uses `WCSession.transferUserInfo` → queued by iOS, delivers
    ///     even if iPhone app is backgrounded / killed / out of range.
    ///     No `isReachable` gate.
    ///   - Fire-and-forget: no `replyHandler`, no `await`. Watch UI must
    ///     transition immediately (`PickerViewModel.startFromWatch` does
    ///     this via a locally-minted sessionId + mock snapshot).
    ///   - Carries `sessionId` (locally minted by Watch) in payload —
    ///     iPhone's `onStartFromWatch` orchestrator uses it as INSERT
    ///     OR IGNORE key (per Q5 first-write-wins).
    ///
    /// The reverse reply (iPhone's `start-reconcile` envelope confirming
    /// `created` vs `conflict`) lands via `didReceiveUserInfo` and
    /// surfaces in `@Published lastReconcile`. D31 wires conflict UI;
    /// D29/D30 just log + diagnostic.

    // ---------------------------------------------------------------
    // 2026-05-29 deep-night smoke fix (Bug 3) — iPhone-initiated end
    // notify channel for SetLoggerView auto-dismiss.
    //
    // didReceiveMessage(end-session, side='iphone') already calls
    // `sessionController.end()` (HK teardown). We additionally publish
    // the sessionId here so SwiftUI views can subscribe + dismiss UI:
    //
    //   SetLoggerView .onChange(of: coordinator.lastIncomingEnd) {
    //       if $0 == snapshot.sessionId { dismiss() }
    //   }
    //
    // Independent of `lastInbound` (diagnostic string) — type-safe
    // String? so subscribers can pattern-match.
    // ---------------------------------------------------------------
    @Published private(set) var lastIncomingEnd: String?

    // ---------------------------------------------------------------
    // cast-session inbound (2026-06-27, 投影 Watch).
    //
    // The iPhone's `pushCastToWatch` dual-fires a `cast-session` envelope
    // (sendMessage instant + transferUserInfo backstop, SAME msgId) carrying
    // the full session snapshot. We decode + publish here; `PickerRootView`
    // subscribes via `.onChange(of: coordinator.pendingCast)` and routes:
    //   idle → open the session / same-id → no-op / different-id → conflict
    //   alert. The `token` makes every accepted cast a distinct value so
    //   `.onChange` fires even when the same session is re-cast (snapshot may
    //   compare equal). `lastCastMsgId` drops the dual-fire's second leg.
    //
    // Distinct from D29 `live-mirror` (only PROJECTS onto an already-open
    // session) — this OPENS one. See `src/services/watchSessionCast.ts`.
    // ---------------------------------------------------------------
    @Published private(set) var pendingCast: CastRequest?

    /// Last cast `msgId` published — dedups the dual-fire (instant + TUI
    /// share one msgId). A fresh cast always carries a new msgId.
    private var lastCastMsgId: String?

    /// Monotonic token stamped onto each accepted `CastRequest` so re-casting
    /// the same session (equal snapshot) still changes `pendingCast` → fires
    /// the subscriber's `.onChange`.
    private var castToken: Int = 0

    /// D31 wave 2 (2026-05-29 late) — cache of the most recently sent
    /// `start-from-watch` envelope, for the conflict-resolve resend
    /// path. When iPhone replies `start-reconcile{status:'conflict'}`
    /// and the user picks "中止 iPhone 保留 Watch" in the alert, the
    /// resolve flow needs two FIFO-ordered envelopes:
    ///   (1) `start-resolve` — iPhone discards the existing losing
    ///       session row.
    ///   (2) `start-from-watch` (resent) — iPhone re-processes the
    ///       Watch's create request, now with no existing-active
    ///       conflict to reject against → INSERT OR IGNORE proceeds.
    ///
    /// We cache the envelope (rather than just the args) so the resend
    /// is byte-identical except for a fresh msgId + ts (so iPhone's
    /// dedupe ring buffer doesn't drop it as a re-arrival of the
    /// already-seen original).
    private var lastStartFromWatchEnvelope: [String: Any]?

    /// `lockEpoch` (#55 ①, ADR-0028, 2026-07-05 — ADDITIVE OPTIONAL, defaulted
    /// so existing call sites are untouched): the edit-token epoch this Watch
    /// will HOLD for the Watch-led session (fresh-machine castInitiated bump —
    /// the caller computes it via the pure reducer so the wire value can't
    /// drift from EditLockMachine). Rides the payload as its own independent
    /// key; the iPhone adopts LOCKED at this epoch right after reconcile,
    /// closing the sim-visible race where the initial force-push mirror beat
    /// session creation and was dropped by the recv-mirror unpaired guard.
    func sendStartFromWatchTUI(
        sessionId: String,
        templateId: String?,
        programCycleId: String?,
        intensityId: String?,
        idTree: [String: Any]? = nil,
        lockEpoch: Int? = nil
    ) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "start-from-watch TUI skip: not activated"
            return
        }
        guard !sessionId.isEmpty else {
            lastOutbound = "start-from-watch TUI skip: empty sessionId"
            return
        }

        // Payload shape per `StartFromWatchPayload` in
        // `src/adapters/watch/payloadSchema.ts`.
        //
        // 2026-05-29 deep-night B1 root cause FIX:
        //   Pre-fix used `NSNull()` for absent optionals (e.g.
        //   programCycleId / intensityId on the planned-row tap path
        //   where they're always nil). WCSession.sendMessage AND
        //   transferUserInfo both REJECT envelopes containing NSNull
        //   with `WCError.payloadUnsupportedTypes (code 7010)`. Bug
        //   was latent for template-tap path (user always picked
        //   non-nil program + intensity) but fatal for planned-tap
        //   (where those fields are nil by-construction). Diag chain:
        //   D1 smoke → iPhone never received envelope → enriched
        //   errorHandler surfaced 'msg ERR code=7010 Payload contains
        //   unsupported type' on Watch DBG overlay.
        //
        // Fix: build dict conditionally — omit keys whose value is
        // nil. iPhone JS side receives `undefined` for missing keys
        // (TS type `templateId?: string | null` accepts both); the
        // `truthy` checks in onStartFromWatch handle them identically.
        var payload: [String: Any] = ["sessionId": sessionId]
        if let templateId { payload["templateId"] = templateId }
        if let programCycleId { payload["programCycleId"] = programCycleId }
        if let intensityId { payload["intensityId"] = intensityId }
        // Phase C-id (2026-07-05) — Watch-minted session_exercise / set id tree
        // (`seIds` + `setIds[][]`) so the iPhone adopts ids verbatim (both
        // devices share ids from the first frame). Omitted (nil) → iPhone mints
        // its own (legacy). Pure String / [String] / [[String]] → WCSession-safe
        // (no NSNull), matching the omit-nil discipline above. Cached into
        // `lastStartFromWatchEnvelope` so a conflict-resolve resend carries it.
        if let idTree { payload["idTree"] = idTree }
        // #55 ① — independent optional payload key (omit-when-nil per the B1
        // NSNull lesson above). Pre-#55 iPhones ignore unknown keys.
        if let lockEpoch { payload["lockEpoch"] = lockEpoch }
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "start-from-watch",
            "payload": payload,
        ]

        // D31 wave 2 cache — remember the envelope for potential
        // conflict-resolve resend (see resendStartFromWatch below).
        lastStartFromWatchEnvelope = envelope

        // NEW-Q50 D29 dual-fire (added 2026-05-29 night smoke fix):
        // iOS TUI (transferUserInfo) delivery latency is unpredictable
        // when iPhone is foregrounded — observed empirically that
        // envelopes can sit in queue for minutes despite reachable
        // state. To get immediate UX when iPhone is at hand, ALSO fire
        // `sendMessage` (instant path, replyHandler:nil so no ack
        // dance). iPhone's `onStartFromWatch` orchestrator is
        // idempotent (INSERT OR IGNORE keyed on sessionId per Q5
        // first-write-wins) so dual-delivery is safe — whichever
        // envelope lands first wins, the second hit becomes a no-op
        // at the DB layer.
        //
        // Background-killable scenario (the NEW-Q50 core promise)
        // still works because: isReachable=false → sendMessage skip,
        // TUI keeps queue + iOS delivers on next iPhone wake.
        session.transferUserInfo(envelope)
        var sendMsgStatus = "tui"
        if session.isReachable {
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    // 2026-05-29 B1 diag → permanent defensive log:
                    // Pre-change this was a no-op (`{ _ in }`) which
                    // silently swallowed errors. The B1 smoke surfaced
                    // a NSNull payload bug specifically because we
                    // started writing the error code to lastOutbound:
                    // 'msg ERR code=7010 Payload contains unsupported
                    // type' immediately pointed at the root cause.
                    //
                    // Keep this enrichment long-term — silent swallowing
                    // hides real bugs. WatchSettingsView surfaces
                    // lastOutbound for ad-hoc diag if a future issue
                    // recurs.
                    //
                    // Common WCError codes (Apple docs):
                    //   7004 notReachable — isReachable flipped false
                    //                       between check + actual send
                    //   7007 sessionNotActivated — WC deactivated mid-send
                    //   7010 payloadUnsupportedTypes — NSNull / custom
                    //                                  object in payload
                    //   7016 messageReplyTimedOut — receiver got it but
                    //                               didn't reply in 5s
                    //                               (cosmetic here)
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            sendMsgStatus = "tui+msg"
        }
        lastOutbound = "start-from-watch \(sendMsgStatus) sent sess=\(prefix8(sessionId))"
    }

    /// D31 (2026-05-29 late) — Watch → iPhone conflict resolution outbound.
    ///
    /// Fires when the user picked "中止 iPhone 保留 Watch" in the conflict
    /// alert sheet that landed after `start-reconcile { status: 'conflict' }`.
    /// Tells iPhone to hard-delete its now-losing session row (per
    /// NEW-Q50 Q5 escalation tail — first-write-wins is being overridden
    /// by explicit user choice on Watch).
    ///
    /// Fire-and-forget per Q5 design (matches sendStartFromWatchTUI):
    ///   - `transferUserInfo` queues even if iPhone is unreachable.
    ///   - `sendMessage` ALSO fires when reachable for instant UX —
    ///     iPhone's onStartResolve is idempotent (discardSession is a
    ///     sequence of `DELETE WHERE` no-ops on already-deleted rows)
    ///     so dual-delivery is safe.
    ///   - No `replyHandler` / no `await` — caller (alert handler in
    ///     SetLoggerView) dismisses the alert immediately and continues
    ///     the local Watch session. iPhone delivery is best-effort.
    ///
    /// Payload shape matches TS `StartResolvePayload`:
    ///   {localSessionId, existingSessionId}
    /// — both required strings. iPhone uses `existingSessionId` as the
    /// hard-delete target via `discardSession`.
    func sendStartResolveToiPhone(
        localSessionId: String,
        existingSessionId: String
    ) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "start-resolve skip: not activated"
            return
        }
        guard !localSessionId.isEmpty, !existingSessionId.isEmpty else {
            lastOutbound = "start-resolve skip: empty sessionId"
            return
        }

        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "start-resolve",
            "payload": [
                "localSessionId": localSessionId,
                "existingSessionId": existingSessionId,
            ],
        ]

        // Dual-fire like sendStartFromWatchTUI — TUI is the always-on
        // queued path; sendMessage is the instant path when reachable.
        session.transferUserInfo(envelope)
        var status = "tui"
        if session.isReachable {
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "start-resolve msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            status = "tui+msg"
        }
        lastOutbound =
            "start-resolve \(status) sent local=\(prefix8(localSessionId)) → "
            + "discard=\(prefix8(existingSessionId))"
    }

    /// D31 conflict-resolve resend (2026-05-29 late, real-device smoke).
    ///
    /// When the user picks "中止 iPhone 保留 Watch" in the conflict alert,
    /// we need a TWO-envelope sequence (FIFO TUI-ordered):
    ///   1. `start-resolve` — iPhone discards the losing session row.
    ///   2. `start-from-watch` (this method, resent) — iPhone re-processes
    ///      the Watch's create request. Pre-fix, the first start-from-watch
    ///      already landed at step 2 of the original flow, got rejected
    ///      as conflict, and was NEVER re-processed after the discard —
    ///      so iPhone ended up idle with no session at all (smoke ❹(e)
    ///      observed: Watch saved data but no row in iPhone history).
    ///
    /// Re-uses the cached `lastStartFromWatchEnvelope` (set when the
    /// original start-from-watch fired) so the resend carries the same
    /// templateId / programCycleId / intensityId / sessionId without
    /// re-threading those args. Mints a fresh msgId + ts so iPhone's
    /// dedupe ring buffer treats it as a new envelope (not a duplicate
    /// of the already-processed-and-rejected original).
    ///
    /// Silent no-op if no envelope was cached (e.g. iPhone-led
    /// start path, which doesn't go through sendStartFromWatchTUI) or
    /// if WC isn't activated.
    func resendStartFromWatch() {
        guard let session, session.activationState == .activated else {
            lastOutbound = "start-from-watch resend skip: not activated"
            return
        }
        guard var envelope = lastStartFromWatchEnvelope else {
            lastOutbound = "start-from-watch resend skip: no cached envelope"
            return
        }
        // Re-key msgId + ts so iPhone's dedupe doesn't drop the resend.
        envelope["msgId"] = UUID().uuidString
        envelope["ts"] = Int64(Date().timeIntervalSince1970 * 1000)
        // Update cache to the new envelope (idempotent on repeat resends).
        lastStartFromWatchEnvelope = envelope

        session.transferUserInfo(envelope)
        var status = "tui"
        if session.isReachable {
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "start-from-watch resend msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            status = "tui+msg"
        }
        lastOutbound = "start-from-watch resend \(status) sent"
    }

    /// D31 wave 2 (2026-05-29 late) — Watch → iPhone abort outbound.
    ///
    /// Fires when the user tapped [放棄] in FinishPageView. Tells iPhone
    /// to hard-delete the session row (via `discardSession` cascade —
    /// same helper start-resolve uses). Semantically distinct from
    /// end-session (which preserves the row in history); discard means
    /// "this session never happened".
    ///
    /// Payload mirrors `EndSessionPayload` shape: `{sessionId, side}`.
    /// iPhone's `onDiscardSession` filters `side === 'watch'` (defensive;
    /// iPhone-initiated discard is not a defined path).
    ///
    /// Fire-and-forget per D31 design (matches sendStartResolveToiPhone):
    ///   - `transferUserInfo` queues even if iPhone is unreachable.
    ///   - `sendMessage` ALSO fires when reachable for instant UX —
    ///     iPhone's onDiscardSession is idempotent (discardSession is
    ///     a sequence of `DELETE WHERE` no-ops on already-deleted rows)
    ///     so dual-delivery is safe.
    ///   - No `replyHandler` / no `await` — caller (FinishPageView's
    ///     onAbort handler) dismisses + ends HK immediately.
    func sendDiscardToiPhone(sessionId: String) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "discard-session skip: not activated"
            return
        }
        guard !sessionId.isEmpty else {
            lastOutbound = "discard-session skip: empty sessionId"
            return
        }

        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "discard-session",
            "payload": [
                "sessionId": sessionId,
                "side": "watch",
            ],
        ]

        session.transferUserInfo(envelope)
        var status = "tui"
        if session.isReachable {
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "discard-session msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            status = "tui+msg"
        }
        lastOutbound = "discard-session \(status) sent sess=\(prefix8(sessionId))"
    }

    // MARK: - Outbound: lock-* (ADR-0028 cast edit-token lock)

    /// Send a lock-* envelope to iPhone, DUAL-FIRED (instant `sendMessage` +
    /// durable `transferUserInfo`), mirroring `sendStartResolveToiPhone`. The
    /// receiver dedupes by msgId; the pure state machine's epoch guards make a
    /// double-delivery idempotent. `snapshot` is the holder's flushed final tree
    /// (grant / sync) — nil for request / ack / takeover. Called by `CastEditLock`
    /// when the state machine emits a `.send` effect.
    func sendLock(
        kind: LockMessageKind,
        sessionId: String,
        epoch: Int,
        snapshot: SessionSnapshot?
    ) {
        guard let session, session.activationState == .activated else {
            lastOutbound = "\(kind.rawValue) skip: not activated"
            return
        }
        guard !sessionId.isEmpty else {
            lastOutbound = "\(kind.rawValue) skip: empty sessionId"
            return
        }
        var payload: [String: Any] = [
            "sessionId": sessionId,
            "epoch": epoch,
        ]
        // grant / sync carry the holder's flushed snapshot so the new holder is
        // guaranteed up-to-date before editing (確保已經更新). Encoding omits nil
        // optionals (no NSNull); the iPhone normalises absent → null.
        if let snapshot, let snapDict = snapshotToWireDict(snapshot) {
            payload["snapshot"] = snapDict
        }
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": kind.rawValue,
            "payload": payload,
        ]

        session.transferUserInfo(envelope)
        var status = "tui"
        if session.isReachable {
            session.sendMessage(
                envelope,
                replyHandler: nil,
                errorHandler: { [weak self] err in
                    Task { @MainActor [weak self] in
                        let ns = err as NSError
                        self?.lastOutbound =
                            "\(kind.rawValue) msg ERR code=\(ns.code) \(err.localizedDescription)"
                    }
                }
            )
            status = "tui+msg"
        }
        lastOutbound = "\(kind.rawValue) \(status) sent e\(epoch) sess=\(prefix8(sessionId))"
    }

    /// Send the `handshake` envelope to iPhone and await the Stage 1
    /// reply. Updates `lastOutbound` / `lastInbound` for debug
    /// readout. Idempotent: safe to call from multiple sites (e.g.
    /// cold-launch bootstrap + 🔄 refresh button).
    func requestHandshake(clientVersion: String = "13d.0") async -> Stage1Reply? {
        guard let session, session.activationState == .activated else {
            lastOutbound = "handshake skip: not activated"
            return nil
        }
        guard session.isReachable else {
            lastOutbound = "handshake skip: iPhone unreachable"
            return nil
        }

        let requestId = UUID().uuidString
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "handshake",
            "payload": [
                "requestId": requestId,
                "clientVersion": clientVersion,
                // ADR-0028 restart-resilience — the handshake only ever fires from
                // the picker (PickerViewModel bootstrap/refresh), never from inside
                // a live session, so the Watch has NO local session here. The
                // iPhone uses this to decide whether to re-cast an active session
                // (投影 Watch restore) without yanking a Watch that's merely
                // background→foregrounded mid-session.
                "hasLocalSession": false,
            ],
        ]

        lastOutbound = "handshake req=\(prefix8(requestId))…"

        // Resume-once box + watchdog: WC's errorHandler only covers
        // DELIVERY failure. A force-quit iPhone app is still "reachable"
        // (iOS background-wakes it for sendMessage), but its dead JS layer
        // never calls the reply — so NEITHER replyHandler nor errorHandler
        // fires and a bare continuation would await forever (same failure
        // class as history-request, device-verified 2026-06-11 on #311-A
        // smoke ②). The 6s watchdog resolves nil → picker error state.
        return await withCheckedContinuation { (cont: CheckedContinuation<Stage1Reply?, Never>) in
            let once = WCReplyOnce(cont)

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                // Guard on isResolved: after a SUCCESSFUL reply this task
                // still wakes 6s later — resume() is a no-op then, but the
                // diagnostic write must not overwrite lastOutbound with a
                // fake timeout (F2, 2026-06-12 audit).
                guard !once.isResolved else { return }
                self?.lastOutbound = "handshake timeout: no reply in 6s"
                once.resume(nil)
            }

            session.sendMessage(
                envelope,
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        let stage1 = Stage1Reply.parse(from: reply)
                        // Race check: drop replies that don't echo our
                        // current requestId (e.g. stale reply for a
                        // previous launch's nonce).
                        guard let stage1, stage1.requestId == requestId else {
                            self?.lastInbound = "handshake reply: malformed or stale"
                            once.resume(nil)
                            return
                        }
                        self?.lastInbound =
                            "stage1 reply templates=\(stage1.prefetch.templates.count)"
                        + (stage1.hasActiveSession ? " (active)" : "")
                        once.resume(stage1)
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.lastOutbound =
                            "handshake err: \(error.localizedDescription)"
                        once.resume(nil)
                    }
                }
            )
        }
    }

    // MARK: - Outbound: history-request (#311-A, D15 📊 pull-on-tap)
    //
    // Request one exercise's training history from iPhone and await the reply.
    // Mirrors `requestHandshake`: a `history-request` envelope (WC kind #18,
    // per `src/adapters/watch/payloadSchema.ts` `HistoryRequestPayload
    // {requestId, exerciseId}`) sent via `sendMessage(_:replyHandler:
    // errorHandler:)`. The REPLY is NOT a modelled WC kind — it rides the
    // replyHandler ack (request-reply PULL pattern), shape per TS
    // `WatchHistoryReplyPayload` (`src/adapters/watch/watchHistory.ts`), parsed
    // by `ExerciseHistoryReply.parse`.
    //
    // The iPhone side is `onHistoryRequest(db, env, reply)` registered via
    // `addMessageListener('history-request', …)` in `app/(tabs)/index.tsx`; it
    // pulls SQLite, formats DISPLAY-READY records (date label localised +
    // kg/lb converted) and replies `toWireRecord({...ok, records})`.
    //
    // Race-resistance: a fresh `requestId` is minted per call and the reply's
    // `requestId` is checked before resolving (late replies for a previous
    // request drop → nil → error state).
    //
    // Returns nil on:
    //   - WC not activated / not reachable / not supported / empty exerciseId
    //   - no reply within 6s (explicit watchdog below). WC's errorHandler is
    //     delivery-only: a force-quit iPhone app stays "reachable" and gets
    //     background-woken, but its dead JS layer never replies, so NEITHER
    //     closure fires (device-verified 2026-06-11; falsified the earlier
    //     "framework ~5s timeout is the backstop" assumption). The watchdog
    //     + MainActor `WCReplyOnce` box is the real never-hang guarantee.
    //   - Reply shape undecodable / requestId mismatch
    func requestExerciseHistory(exerciseId: String) async -> ExerciseHistoryReply? {
        guard let session, session.activationState == .activated else {
            lastOutbound = "history skip: not activated"
            return nil
        }
        guard session.isReachable else {
            lastOutbound = "history skip: iPhone unreachable"
            return nil
        }
        guard !exerciseId.isEmpty else {
            lastOutbound = "history skip: empty exerciseId"
            return nil
        }

        let requestId = UUID().uuidString
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "history-request",
            "payload": [
                "requestId": requestId,
                "exerciseId": exerciseId,
            ],
        ]

        lastOutbound = "history req=\(prefix8(requestId))… ex=\(prefix8(exerciseId))"

        return await withCheckedContinuation { (cont: CheckedContinuation<ExerciseHistoryReply?, Never>) in
            let once = WCReplyOnce(cont)

            // Watchdog: WC's errorHandler only covers DELIVERY failure. A
            // killed iPhone app is still "reachable" (iOS wakes it in the
            // background), so a dead JS layer means neither replyHandler nor
            // errorHandler ever fires — without this the history view spins
            // forever (device-verified 2026-06-11).
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                // Guard on isResolved: after a SUCCESSFUL reply this task
                // still wakes 6s later — resume() is a no-op then, but the
                // diagnostic write must not overwrite lastOutbound with a
                // fake timeout (F2, 2026-06-12 audit).
                guard !once.isResolved else { return }
                self?.lastOutbound = "history timeout: no reply in 6s"
                once.resume(nil)
            }

            session.sendMessage(
                envelope,
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        let parsed = ExerciseHistoryReply.parse(
                            from: reply, expectedRequestId: requestId
                        )
                        if let parsed {
                            self?.lastInbound =
                                "history reply ok=\(parsed.ok) records=\(parsed.records.count)"
                        } else {
                            self?.lastInbound = "history reply: malformed or stale"
                        }
                        once.resume(parsed)
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.lastOutbound =
                            "history err: \(error.localizedDescription)"
                        once.resume(nil)
                    }
                }
            )
        }
    }

    // MARK: - Outbound: notes-request (Goal 3a, 備註 ⋯ menu pull-on-tap)
    //
    // Request one exercise's per-exercise global note from iPhone and await the
    // reply. Mirrors `requestExerciseHistory` exactly: a `notes-request` envelope
    // (WC kind #19, per `NotesRequestPayload {requestId, exerciseId}`) sent via
    // `sendMessage(_:replyHandler:errorHandler:)`. The REPLY is NOT a modelled WC
    // kind — it rides the replyHandler ack (request-reply PULL), shape per TS
    // `WatchNotesReplyPayload` (`src/adapters/watch/watchNotes.ts`), parsed by
    // `ExerciseNotesReply.parse`.
    //
    // The per-exercise note is pulled on demand (not on the Stage 1 prefetch —
    // envelope cap, see `loadTemplateExerciseTree`). iPhone side:
    // `onNotesRequest(db, env, reply)` registered via
    // `addMessageListener('notes-request', …)` in `app/(tabs)/index.tsx`; it
    // reads `exercise.notes` and replies `toWireRecord({...ok, notes})`.
    //
    // Same never-hang guarantees as history: a fresh `requestId` per call +
    // explicit 6s watchdog + `WCReplyOnce` box (a killed iPhone app stays
    // "reachable" but its dead JS never replies — device-verified rationale in
    // `requestExerciseHistory`). Returns nil → the view's `.error` state.
    func requestExerciseNotes(exerciseId: String) async -> ExerciseNotesReply? {
        guard let session, session.activationState == .activated else {
            lastOutbound = "notes skip: not activated"
            return nil
        }
        guard session.isReachable else {
            lastOutbound = "notes skip: iPhone unreachable"
            return nil
        }
        guard !exerciseId.isEmpty else {
            lastOutbound = "notes skip: empty exerciseId"
            return nil
        }

        let requestId = UUID().uuidString
        let envelope: [String: Any] = [
            "msgId": UUID().uuidString,
            "ts": Int64(Date().timeIntervalSince1970 * 1000),
            "kind": "notes-request",
            "payload": [
                "requestId": requestId,
                "exerciseId": exerciseId,
            ],
        ]

        lastOutbound = "notes req=\(prefix8(requestId))… ex=\(prefix8(exerciseId))"

        return await withCheckedContinuation { (cont: CheckedContinuation<ExerciseNotesReply?, Never>) in
            let once = WCReplyOnce(cont)

            // Watchdog: WC's errorHandler only covers DELIVERY failure. A killed
            // iPhone app is still "reachable" (iOS wakes it in the background),
            // so a dead JS layer means neither closure ever fires without this
            // (device-verified 2026-06-11 on history; same guarantee here).
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !once.isResolved else { return }
                self?.lastOutbound = "notes timeout: no reply in 6s"
                once.resume(nil)
            }

            session.sendMessage(
                envelope,
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        let parsed = ExerciseNotesReply.parse(
                            from: reply, expectedRequestId: requestId
                        )
                        if let parsed {
                            self?.lastInbound =
                                "notes reply ok=\(parsed.ok) len=\(parsed.notes.count)"
                        } else {
                            self?.lastInbound = "notes reply: malformed or stale"
                        }
                        once.resume(parsed)
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        self?.lastOutbound =
                            "notes err: \(error.localizedDescription)"
                        once.resume(nil)
                    }
                }
            )
        }
    }
}

/// Resume-once box for a continuation with three competing resume paths
/// (reply / error / watchdog). MainActor-isolated, so the nil-out
/// check-and-set is serialized — no lock, no double-resume. Shared by
/// every request-reply PULL on this coordinator (handshake / history);
/// any new PULL kind must use this + a watchdog (see skill
/// `wc-add-envelope-kind` gotcha 2).
@MainActor
private final class WCReplyOnce<Reply> {
    private var cont: CheckedContinuation<Reply?, Never>?

    /// `true` once any path (reply / error / watchdog) has resumed.
    /// The watchdog branch MUST check this before writing its timeout
    /// diagnostic string: `resume` itself is a safe no-op after the
    /// reply landed, but an unconditional `lastOutbound = "… timeout"`
    /// 6s after a SUCCESSFUL pull would overwrite the truth and leave
    /// the Settings debug readout lying (audit 2026-06-12 F2 — that
    /// readout is a primary device-debug tool, e.g. the B1 7010 hunt).
    var isResolved: Bool { cont == nil }

    init(_ cont: CheckedContinuation<Reply?, Never>) {
        self.cont = cont
    }

    func resume(_ value: Reply?) {
        cont?.resume(returning: value)
        cont = nil
    }

    // ⚠️ DO NOT DELETE — this empty deinit is a Swift compiler workaround,
    // not dead code. Without it, Release (`-O`) builds crash the compiler:
    //
    //   While running pass SILFunctionTransform "EarlyPerfInliner"
    //   on SILFunction "@…WCReplyOnce…CfD"   (CfD = deallocating deinit)
    //   → swift-frontend SIGSEGV in
    //     isCallerAndCalleeLayoutConstraintsCompatible(FullApplySite)
    //
    // The performance inliner trips over the *synthesized* deinit of this
    // generic @MainActor class; giving it an explicit (empty) deinit body
    // dodges the bug. Debug (`-Onone`) never runs that pass, which is why
    // the WatchPreview compile gate stays green while `Product ▸ Archive`
    // fails — first archive attempt 2026-07-10.
    //
    // Semantics are unchanged: `cont` is still released exactly as before.
    // Retest before removing: xcodebuild -target "TrainingLog Watch Watch App"
    //   -configuration Release -sdk watchos
    deinit {}
}

// MARK: - WCSessionDelegate

extension WatchConnectivityCoordinator: WCSessionDelegate {

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let error {
                self.status = .failed(error.localizedDescription)
                return
            }
            switch activationState {
            case .activated:
                self.status = .activated
            case .inactive:
                self.status = .inactive
            case .notActivated:
                self.status = .failed("notActivated")
            @unknown default:
                self.status = .failed("unknown")
            }
        }
    }

    // MARK: - Phase C-core reverse-sync inbound (2026-06-26)

    /// applicationContext backstop. The iPhone producer's
    /// `updateApplicationContext(payload)` lands here as the RAW snapshot dict
    /// (NO {kind,payload} envelope — mirrors the Watch's own forward appContext
    /// shape). Latest-state-replace, OS-paced. The Watch's
    /// `didReceiveApplicationContext` slot was previously unused (forward
    /// appContext flows Watch→iPhone), so this collides with nothing.
    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        ingestReverseMirror(applicationContext)
    }

    /// Common ingest for both reverse-sync channels (sendMessage fast-lane +
    /// applicationContext backstop). Pure gate (originator + per-session rev
    /// high-water) then applies on the MainActor via `reverseSyncApply`.
    /// Dropped silently when no SetLoggerView is mounted (`reverseSyncApply ==
    /// nil`) — there's no live session to apply onto.
    nonisolated func ingestReverseMirror(_ dict: [String: Any]) {
        // originator filter — drop own-watch echoes + anything not from iPhone.
        guard let originator = dict["originator"] as? String, originator == "iphone" else {
            Task { @MainActor [weak self] in self?.lastInbound = "rev-mirror drop: not-iphone" }
            return
        }
        guard let sessionId = dict["sessionId"] as? String, !sessionId.isEmpty else { return }
        // rev unbox — tolerate Int64 / Int / NSNumber (WC unboxes inconsistently
        // across iOS versions; same pattern as StartReconcileResult).
        let revRaw = dict["rev"]
        let rev: Int64? = (revRaw as? Int64)
            ?? (revRaw as? Int).map(Int64.init)
            ?? (revRaw as? NSNumber)?.int64Value
        Task { @MainActor [weak self] in
            guard let self else { return }
            // rev high-water — mirror the iPhone onLiveMirror guard: rev <=
            // lastApplied → drop (a late appContext can't clobber a fresher
            // sendMessage, and the dual-fire's second leg is absorbed here).
            if let rev {
                if let prev = self.lastAppliedIphoneRev[sessionId], rev <= prev {
                    self.lastInbound = "rev-mirror stale rev=\(rev)<=\(prev)"
                    return
                }
                self.lastAppliedIphoneRev[sessionId] = rev
            }
            guard let snap = SessionSnapshot.decodeInbound(dict) else {
                self.lastInbound = "rev-mirror bad-payload"
                return
            }
            guard let apply = self.reverseSyncApply else {
                self.lastInbound = "rev-mirror no-session (drop)"
                return
            }
            // ADR-0028 — feed the holder epoch into the lock machine AND let it
            // gate the apply. Cast session: apply only when this side is LOCKED /
            // REQUESTING at == (or a strictly-greater epoch that demotes us);
            // ignore a same-epoch echo once we're the HOLDER; drop a stale lower
            // epoch — this defends a Watch holder against a stray reverse-mirror
            // from a still-locked iPhone. Watch-led (UNPAIRED) / no lock bound →
            // always apply (unchanged C-core behaviour).
            let epoch = unboxWCInt(dict["epoch"])
            let shouldApply = self.editLock?.noteMirrorEpoch(epoch) ?? true
            guard shouldApply else {
                self.lastInbound = "rev-mirror lock-gated drop e=\(epoch.map(String.init) ?? "nil")"
                return
            }
            apply.applyRemote(snap)
            let revStr = snap.rev.map(String.init) ?? "nil"
            self.lastInbound =
                "rev-mirror applied ex=\(snap.exercises.count) rev=\(revStr)"
        }
    }

    // MARK: - cast-session inbound (2026-06-27, 投影 Watch)

    /// Decode a `cast-session` envelope + publish a `CastRequest` for
    /// `PickerRootView` to route. Shared by the instant (sendMessage) +
    /// backstop (TUI) channels; dedups by `msgId` so the dual-fire only
    /// routes once. The envelope payload is `{ sessionId, snapshot }`
    /// (mirrors `StartFromIphonePayload`); the inner `snapshot` is the
    /// start-from-watch wire tree (`snapshotToWire`) which decodes via the
    /// same `SessionSnapshot.decodeInbound` the reverse mirror uses.
    nonisolated func ingestCast(_ envelope: [String: Any]) {
        guard
            let payload = envelope["payload"] as? [String: Any],
            let snapDict = payload["snapshot"] as? [String: Any]
        else { return }
        let msgId = (envelope["msgId"] as? String) ?? ""
        // ADR-0028 — the initial edit-token epoch the iPhone (cast initiator +
        // holder, 發起方初握) seeded. The Watch adopts it + goes LOCKED on mount.
        // Absent (pre-0028 cast) → 0 → the Watch falls back to locked at epoch 0.
        let epoch = unboxWCInt(payload["epoch"]) ?? 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Drop the dual-fire's second leg (instant + TUI share one msgId).
            if !msgId.isEmpty, self.lastCastMsgId == msgId {
                self.lastInbound = "cast dup msgId drop"
                return
            }
            guard let snap = SessionSnapshot.decodeInbound(snapDict) else {
                self.lastInbound = "cast bad-payload"
                return
            }
            self.lastCastMsgId = msgId
            self.castToken &+= 1
            self.pendingCast = CastRequest(snapshot: snap, epoch: epoch, token: self.castToken)
            self.lastInbound =
                "cast sess=\(self.prefix8(snap.sessionId)) ex=\(snap.exercises.count) e\(epoch)"
        }
    }

    /// Inbound handler. Called on a WC-internal background thread.
    /// Per D7-Swift scope: only `end-session` with `side == 'iphone'`
    /// is honoured. Any other shape → reply non-ok and drop.
    ///
    /// Reply MUST be called within ~5s (WC framework constraint).
    /// `sessionController.end()` calls `discardWorkout()` which is
    /// synchronous on watchOS 11+ → reply lands well within budget.
    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        // Phase C-core reverse-sync fast lane (2026-06-26). The iPhone
        // dual-fires a 'live-mirror' envelope ({kind,payload}); the payload IS
        // the raw snapshot dict (mirrors the Watch's own forward shape). Ack
        // immediately so iOS doesn't 7016-time-out the leg, then ingest.
        if message["kind"] as? String == "live-mirror" {
            if let payload = message["payload"] as? [String: Any] {
                ingestReverseMirror(payload)
            }
            replyHandler(["ok": true])
            return
        }
        // cast-session fast lane (2026-06-27, 投影 Watch). Ack {ok:true}
        // immediately so iPhone's pushCastToWatch flips is_watch_tracked +
        // toasts「已投影至手錶」(and iOS doesn't 7016-time-out the leg); the
        // actual idle/conflict routing happens async in PickerRootView. The
        // TUI backstop (same msgId) is deduped in ingestCast.
        if message["kind"] as? String == "cast-session" {
            ingestCast(message)
            replyHandler(["ok": true])
            return
        }
        // ADR-0028 lock-* fast lane (cast edit-token handshake). Ack {ok:true}
        // immediately so iOS doesn't 7016-time-out the leg, then route to the
        // edit-lock state machine on the MainActor. The dual-fire's TUI leg
        // (same msgId) lands in didReceiveUserInfo; CastEditLock dedups by msgId.
        if let k = message["kind"] as? String, k.hasPrefix("lock-") {
            let env = message
            Task { @MainActor [weak self] in self?.editLock?.handleLockEnvelope(env) }
            replyHandler(["ok": true])
            return
        }
        // Synchronous validation — reject malformed envelopes inline.
        guard
            let kind = message["kind"] as? String,
            kind == "end-session"
        else {
            replyHandler(["ok": false, "code": "unknown-kind"])
            return
        }
        guard
            let payload = message["payload"] as? [String: Any],
            let sessionId = payload["sessionId"] as? String,
            let side = payload["side"] as? String
        else {
            replyHandler(["ok": false, "code": "bad-payload"])
            return
        }
        // Defensive: ignore self-echo. iPhone-initiated msgs carry
        // side='iphone'; Watch should never receive its own outbound.
        // If we DO receive side='watch' here, drop it silently rather
        // than re-trigger SessionController.end() on a Watch-led msg
        // we already started locally.
        guard side == "iphone" else {
            replyHandler(["ok": false, "code": "wrong-side"])
            return
        }

        let msgId = (message["msgId"] as? String) ?? "?"

        Task { @MainActor [weak self] in
            guard let self else {
                replyHandler(["ok": false, "code": "deinit"])
                return
            }
            self.lastInbound = "end sess=\(self.prefix8(sessionId))… msgId=\(self.prefix8(msgId))…"
            // #6 F1 (2026-07-06) — dual-fire dedup by sessionId. Both the
            // interactive and the durable (transferUserInfo) legs carry the
            // SAME sessionId; whichever lands SECOND is dropped here. Without
            // this, a LATE durable leg (iOS may deliver transferUserInfo well
            // after sendMessage) could call end() again AFTER the user started
            // a NEW session — and end()'s state-only guard (.active → tears
            // down) would kill that new session. A genuinely new end carries a
            // different sessionId and is NOT skipped. Still ack so iPhone's 5s
            // reconcile is satisfied.
            if self.lastIncomingEnd == sessionId {
                replyHandler(["ok": true])
                return
            }
            // SessionController.end() is idempotent — re-call on already-
            // ended state is a no-op (early return via State switch).
            // Same behaviour for Watch-led: when Watch initiates end()
            // locally then iPhone bounces end-session(side:'iphone') back,
            // this call is a no-op and we just reply ack so iPhone's
            // 5s reconcile sees the ack.
            await self.sessionController.end()
            // 2026-05-29 deep-night smoke fix (Bug 3): publish the
            // sessionId so SetLoggerView can subscribe + auto-dismiss.
            // Set BEFORE replyHandler so iPhone gets ack with UI already
            // teared down (no double-trigger surface).
            self.lastIncomingEnd = sessionId
            replyHandler(["ok": true])
        }
    }

    // MARK: - NEW-Q50 D30 — Reverse TUI inbound
    //
    // iPhone replies to Watch-initiated `start-from-watch` (TUI) via
    // its own `sendUserInfo(makeEnvelope('start-reconcile', ...))`
    // (per `app/(tabs)/index.tsx` D9 wave-2 wire-in). The iOS WC
    // framework delivers it here regardless of foreground state.
    //
    // We parse the envelope by `kind` and route:
    //   - `start-reconcile` → publish to `lastReconcile` (D31 conflict
    //     UI subscribes; D29/D30 just diagnostic).
    //   - Other kinds → drop silently (forward-compat for D32 set/etc.
    //     when those land via appContext instead).
    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any] = [:]
    ) {
        // Synchronous envelope shape validation; bail before MainActor hop
        // if it's noise (e.g. lib housekeeping payload).
        guard let kind = userInfo["kind"] as? String else { return }
        // cast-session TUI backstop (2026-06-27, 投影 Watch). Same envelope the
        // instant sendMessage leg carries; `ingestCast` dedups by msgId so
        // whichever leg lands second is dropped. When iPhone is unreachable at
        // cast time ONLY this leg arrives — on the Watch's next wake — which is
        // what makes「已送出，手錶開啟後帶入」literally true.
        if kind == "cast-session" {
            ingestCast(userInfo)
            return
        }
        // ADR-0028 lock-* TUI backstop. Same envelope the instant sendMessage leg
        // carries; CastEditLock dedups by msgId so whichever leg lands second is
        // dropped. When iPhone is unreachable at send time ONLY this leg arrives.
        if kind.hasPrefix("lock-") {
            let env = userInfo
            Task { @MainActor [weak self] in self?.editLock?.handleLockEnvelope(env) }
            return
        }
        // #6 (2026-07-06) — end-session DURABLE (TUI) backstop. The iPhone now
        // dual-fires the end envelope (sendMessage + transferUserInfo, SAME
        // msgId — `watchSessionEnd.ts`), so an iPhone-led end reaches a
        // BACKGROUNDED / asleep Watch on its next wake via this durable leg.
        // Previously end-session rode ONLY the interactive sendMessage lane
        // (`didReceiveMessage` above), which iOS never delivers to a suspended
        // Watch app → the mirror stayed "live" after the iPhone had ended it
        // ("結束沒同步", #6 downstream ①). Mirror that handler's action; the TUI
        // lane owes no reply. `SessionController.end()` is idempotent, so if the
        // instant leg already ended this session in foreground, this durable
        // leg is a harmless no-op.
        if kind == "end-session" {
            guard
                let payload = userInfo["payload"] as? [String: Any],
                let sessionId = payload["sessionId"] as? String,
                let side = payload["side"] as? String,
                side == "iphone"
            else { return }
            let msgId = (userInfo["msgId"] as? String) ?? "?"
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastInbound = "end(TUI) sess=\(self.prefix8(sessionId))… msgId=\(self.prefix8(msgId))…"
                // #6 F1 (2026-07-06) — dedup with the interactive leg (same
                // sessionId). Prevents a LATE durable leg from ending a newer
                // session the user started after this end was already handled.
                if self.lastIncomingEnd == sessionId { return }
                await self.sessionController.end()
                self.lastIncomingEnd = sessionId
            }
            return
        }
        guard kind == "start-reconcile" else {
            // Unknown / not-our-business envelope kind. Logged on main
            // actor for diagnostic visibility.
            Task { @MainActor [weak self] in
                self?.lastInbound = "TUI ignored kind=\(kind)"
            }
            return
        }
        guard let payload = userInfo["payload"] as? [String: Any] else {
            Task { @MainActor [weak self] in
                self?.lastInbound = "start-reconcile: bad payload"
            }
            return
        }

        let parsed = StartReconcileResult.parse(from: payload)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastReconcile = parsed
            switch parsed {
            case .created(let sessionId):
                self.lastInbound = "reconcile created sess=\(self.prefix8(sessionId))"
            case .conflict(let local, let existing, _, _):
                self.lastInbound =
                    "reconcile CONFLICT local=\(self.prefix8(local)) "
                    + "vs existing=\(self.prefix8(existing))"
            case .unparseable:
                self.lastInbound = "start-reconcile: unparseable payload"
            }
        }
    }
}

// MARK: - cast-session request (2026-06-27, 投影 Watch)

/// Published by `WatchConnectivityCoordinator.pendingCast` when an inbound
/// `cast-session` envelope decodes. `PickerRootView` observes it and routes
/// (idle → open / same-id → no-op / different-id → conflict alert). `token`
/// is monotonic so re-casting the same session (equal snapshot) still changes
/// the published value → `.onChange` fires.
struct CastRequest: Equatable {
    let snapshot: SessionSnapshot
    /// ADR-0028 — the initial edit-token epoch seeded by the iPhone (cast
    /// initiator + holder). `PickerRootView` threads it to `SetLoggerView` so the
    /// Watch adopts it + mounts LOCKED. 0 ⇒ pre-0028 cast (locked at epoch 0).
    let epoch: Int
    let token: Int
}

/// Tolerant WC integer unbox — JSON numbers arrive as Int / Int64 / NSNumber
/// inconsistently across iOS versions (same pattern as the `rev` / reconcile
/// unboxers). `nonisolated`-safe (pure). Returns nil for a missing / non-numeric.
nonisolated func unboxWCInt(_ raw: Any?) -> Int? {
    if let i = raw as? Int { return i }
    if let i64 = raw as? Int64 { return Int(i64) }
    if let n = raw as? NSNumber { return n.intValue }
    return nil
}

// MARK: - NEW-Q50 D30 — start-reconcile envelope payload

/// Mirror of TS `StartReconcilePayload` (src/adapters/watch/payloadSchema.ts).
/// Discriminated union by `status` field; `'created'` is the success
/// path, `'conflict'` indicates iPhone had a different active session
/// (first-write-wins per Q5).
///
/// `.unparseable` covers wire shape we can't decode — surfaces to UI
/// as a diagnostic so we don't silently swallow protocol drift.
enum StartReconcileResult: Equatable {
    case created(sessionId: String)
    case conflict(
        localSessionId: String,
        existingSessionId: String,
        existingTitle: String,
        existingStartedAt: Int64
    )
    case unparseable

    /// point2 live-sync P3 (2026-06-12) — `nonisolated`: this is a pure
    /// function (no shared state) called synchronously from the
    /// `nonisolated` WCSessionDelegate `didReceiveUserInfo` callback;
    /// without the annotation the file-scope MainActor inference makes
    /// that call a concurrency warning (and a future Swift-6 error).
    /// Same pattern as the coordinator's `nonisolated prefix8`.
    nonisolated static func parse(from payload: [String: Any]) -> StartReconcileResult {
        guard let status = payload["status"] as? String else { return .unparseable }
        guard let sessionId = payload["sessionId"] as? String else { return .unparseable }
        switch status {
        case "created":
            return .created(sessionId: sessionId)
        case "conflict":
            guard
                let existingSessionId = payload["existingSessionId"] as? String,
                let existingTitle = payload["existingTitle"] as? String
            else {
                return .unparseable
            }
            // existingStartedAt is epoch ms; tolerate both Int64 and Int
            // wire shapes (JSON delivers a NSNumber the WC framework
            // unboxes inconsistently across iOS versions).
            let startedAtRaw = payload["existingStartedAt"]
            let existingStartedAt: Int64
            if let i64 = startedAtRaw as? Int64 {
                existingStartedAt = i64
            } else if let i = startedAtRaw as? Int {
                existingStartedAt = Int64(i)
            } else if let n = startedAtRaw as? NSNumber {
                existingStartedAt = n.int64Value
            } else {
                return .unparseable
            }
            return .conflict(
                localSessionId: sessionId,
                existingSessionId: existingSessionId,
                existingTitle: existingTitle,
                existingStartedAt: existingStartedAt
            )
        default:
            return .unparseable
        }
    }
}
