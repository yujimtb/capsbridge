import Foundation
import CoreGraphics
import AppKit
import Carbon
import CoreVideo

// capsbridge v2 (fast): convert a Globe/Fn press into an instant input-source toggle.
// Changes from v1:
//  - Toggle fires on Fn PRESS, not on release (v1 waited for the lone-tap decision at key-up).
//  - Toggle uses TISSelectInputSource directly, not a synthesized Ctrl+Space hotkey.
//  - If another key arrives while Fn is held (Fn used as a real modifier), the toggle
//    is reverted and the Fn flags are flushed, so Fn+key combos still work.
//  - The bare Fn never reaches apps (prevents Fn-hold dictation / AirPods HFP blast).
//  - The duplicate globe keycode-179 event that follows every UC Fn cycle is suppressed.
// v6-probe-gesture (LOG-ONLY): adds a listen-only wide-mask probe tap plus an NSEvent
// global gesture monitor, to observe whether UC forwards trackpad gesture events
// (3/4-finger swipes, pinch, rotate, smart magnify) to the Mac at all, and as what.
// v7-probe (LOG-ONLY): (Q1) scroll events get a full raw-field scan (fields 0..140,
// int + double) for the first 300 events after launch, logging only non-zero fields
// not already in the normal scroll line — hunting for a UC-vs-native distinguisher
// (e.g. a HID sender ID, as Scroll Reverser uses). (Q2) raw-29 gesture detail lines
// try NSEvent.touchesMatchingPhase(.any) to recover finger count, and the detail
// throttle becomes a rolling 120-per-minute window per type instead of 120 ever.
// v8 scrollbridge (ACTIVE): Gate A passed — field 87 is the HID sender ID and
// separates UC (52-bit, > 2^40, changes per connection) from the native Magic
// Trackpad (4295322428, 33-bit). UC scroll arrives with NO momentum phase, which
// is ~85% of a native flick's total travel. v8 therefore, for UC senders only
// (isContinuous=1, momentumPhase=0): (1) amplifies slow drags (max|pd| <= 10)
// x1.75, and (2) synthesizes the missing momentum tail (decay 0.95 per ~17ms)
// after a fast flick ends. Any sender that ever emits momentumPhase != 0 is
// learned as native and never touched. Kill switch: if the file
// ~/Applications/syskey-probe/scrollbridge.off exists, all scroll processing
// is skipped. Synthetic events carry MAGIC userData so our own taps ignore them.
// v8.2 smoothness: Yuji's retest showed v8.1's tail worked but felt choppy
// (ガクガク). Measured causes: (1) the GCD sleep(8ms) poll loop actually posted
// momentum events every ~35-37ms, not 17ms — every completed v8.1 run hit the
// 1.5s cap at 41-44 ticks (should have been ~88 ticks), so steps were 2x too
// big AND the tail was amputated mid-velocity; (2) sbPostMomentum wrote
// DeltaAxis LAST, which per Scroll Reverser's documented trap overwrites
// PointDelta (x8) and FixedPt (x1) — FixedPt lost its fraction entirely;
// (3) pointDelta was rounded per-tick with no sub-pixel carry. v8.2 fixes:
// dedicated mach_wait_until deadline-paced thread (4ms poll, absolute 17ms
// post deadlines), field write order DeltaAxis -> FixedPt -> PointDelta,
// velocity kept fractional in FixedPt units (native fpd ≈ pd/10, from our own
// native logs) with a cumulative-rounding accumulator for pointDelta, tail
// triggered immediately by UC's own closing event (zero deltas + field99=4,
// the same close UC already sends — native gap close->momentum is ~19ms)
// with the old 50ms-silence path kept as fallback (which first posts its own
// field99=4 closing event, per the native lifecycle 99: 1->2->4, mom 0, then
// mom 1->2->3 with field99=0, field100=1 during momentum — all values taken
// from native sender 4295322428 events in log-20261221-1927.txt). End-of-run
// log line now carries post-interval stats (mean/min/max ms); per-tick debug
// lines are enabled by the file ~/Applications/syskey-probe/scrollbridge.debug.
// The probe tap also logs our own MAGIC momentum events ("synthseen") so the
// posted field values can be verified downstream of creation.
// v8.3 smoothness round 2 (Yuji: "だいぶ減ったけど純正には及ばない", evaluated
// in Chrome): three prior-art deltas. (1) Template-copy synthesis (Mos): each
// synthetic event is a copy() of the LAST real UC scroll event of the swipe,
// not a fresh CGEvent — fresh events carry NO IOHIDEvent (verified by trial:
// CGEventCopyIOHIDEvent on a fresh scroll event returns nil), while a copy
// preserves all opaque fields and any attached IOHIDEvent. (2) IOHIDEvent
// sync (Scroll Reverser / MMF): CGEventCopyIOHIDEvent + IOHIDEventSetFloat-
// Value are resolved via dlsym (SkyLight SPI, trial-verified present on this
// Mac); when the template carries an IOHIDEvent, its ScrollY/ScrollX floats
// are set to the tick's FixedPt deltas after all CG fields are written.
// Whether UC events carry an IOHIDEvent at all is logged ("uc iohid=" /
// "synth iohid=") — if absent, this layer cannot differentiate UC and the
// remaining gap is pacing/coalescing only (Plan B would be a virtual HID
// trackpad, NOT built here). (3) 120Hz oversampling: ticks every ~8.33ms
// with per-tick decay 0.95^(8.33/17)≈0.975 and per-tick travel scaled by
// 8.33/17, halving per-frame steps; absolute mach deadlines kept. End-of-run
// summary now also reports % of post intervals within ±3ms of target.
// synthseen additionally logs the NSEvent view of our synthetic events
// (hasPreciseScrollingDeltas, momentumPhase, phase, scrollingDelta) — that
// is exactly what Chromium consumes.
// v8.3.1 (Yuji 19:53: judder is app-independent -> the remaining gap is in
// our event generation/delivery layer, not per-app paths): measured on this
// Mac — main display is 60Hz (CVDisplayLink nominal period 16.66758ms), and
// the v8.3 synthseen arrival intervals still pair up (3-15ms around the
// 8.33ms grid), so some display frames receive 2 events and others 0. Fix:
// ONE post per display frame, phase-locked to a vsync grid. CVDisplayLink
// callbacks in this CLI process burst 21x then stall (trial-verified), so
// the link is used only as a PHASE ANCHOR: every callback records the real
// vsync hostTime, and posts are scheduled on the absolute grid
// anchor + k*period + 2ms. If no anchor ever arrives, fall back to the
// v8.3 120Hz oversample grid. NSEvent check (from v8.3 synthseen, Chrome's
// view): nsPrecise=1, momentumPhase survives conversion (CG 1->NS 1 began,
// CG 2->NS 4 changed), phase=0, scrollingDelta present — momentum IS
// recognized downstream; IOHIDEvent: UC events DO carry one (uc iohid=
// present, hidY tracks fpd1) and template copies preserve it (synth iohid=
// present) — both demoted from primary suspects per the app-independence.
// Template timestamps are overwritten with mach-now at post time (v8.3);
// synthseen now also logs tsAgeMs to prove it from the delivery side.
// v8.3.2 (Yuji 20:01: pointer sticks at the scroll spot after scrolling;
// two-finger touch no longer stops the momentum): two regressions, both
// log-verified. (1) sbPostMomentum never set the event location, so every
// synthetic event was posted at HID level carrying the template's frozen
// pointer location — now overwritten with the CURRENT pointer location at
// every post. (2) The v8.2 cancel narrowing (only pd!=0 / mom!=0 cancels)
// missed UC's stop signal entirely: a two-finger touch during momentum
// produces a zero-delta ScrollPhase(field99)=8 event (observed mid-tail at
// 19:57:55.676, 20:01:36.055, 20:01:37.605 — each time the tail ran on
// until the NEXT swipe's sp=1). Cancel rules are now phase-aware with
// reason= logging: sp=1 Began (any delta), sp=8 stop-touch, nonzero
// delta, sp=2 zero-delta touch-hold, plus key / mouse-down / sustained
// pointer movement (>60pt, via the probe tap) from the probe tap.
// v8.3.3 (stop-latency): any cancel (except native-momentum) synchronously
// posts a zero-delta momentumPhase=Ended frame so apps close their own
// extrapolated inertia instead of coasting ~300ms after our posts stop;
// a generation guard drops timer posts collected before a cancel.
// v8.4 (Yuji 20:16-20:17: the frame-locked v8.3.1+ pacing feels "なんか
// 気持ち悪い"; "ガクつきを除けばv8.3の方が挙動は気持ちよかった"): pacing
// ONLY reverts to the v8.3 style — 120Hz oversampling, ~8.33ms absolute-
// deadline ticks, per-tick decay 0.95^(8.33/17)≈0.975 (velocity stays in
// per-17ms units, so the per-second profile is unchanged). Posts are no
// longer locked to the 16.668ms vsync grid; the display-link anchor code
// still runs and logs (harmless) but never selects frame mode. Everything
// else is v8.3.3 verbatim: template-copy + IOHID sync, fractional-fpd
// accumulator, location overwrite, phase-aware cancels incl. sp=8, and
// the synchronous momentum End frame on cancel with generation guard.
// v8.4 cancel policy (Yuji 20:20, supersedes the stop-behavior items in
// the v8.3.2/v8.3.3 notes above): the stop behavior goes back to v8.3.
// The dedicated stop-signal cancels added in v8.3.2/8.3.3 — sp=1 Began,
// sp=8 stop-touch, sp=2 zero-delta touch-hold, pointer-move (>60pt),
// mouse-down, modifier-change — and the synchronous momentum End frame
// posted on cancel are ALL removed: Yuji's diagnosis is that treating
// "stop" (fingers placed) and "micro-scroll" (small re-scroll) as
// separate modes made them collide and feel wrong (混線). In v8.3 they
// were one gesture continuum: a new gesture's nonzero-delta scrolling
// simply takes the tail over. Remaining cancels: nonzero-delta real
// scroll (reason=new-scroll-delta) and key input (reason=key). The
// generation guard stays, purely as stray-post suppression.

// v8.4.1 (Yuji 20:28: "小さい変位にスクロールの慣性がついてない。変な
// 切り替えついてる？"): YES — measured in the 20:22-20:28 v8.4 log window
// (196 reconstructed UC swipes): both tail triggers gated on the LAST
// event's max|pd| >= 20, a hard cliff. 98 tails started (minimum end_pd
// exactly 20), 88 did not, and 39 of those sat just under the cliff at
// end_pd 8-19 (end fpd 0.7-2.2) — including flicks peaking at pd 50-75
// that decelerated before lift and got ZERO tail. Stationary-end drags
// (end_pd 1-3, end fpd ~= 0.0 creep events) correctly got nothing.
// v8.4.1 makes inertia continuous: the gate is now on the EFFECTIVE end
// velocity in FixedPt units (the exact value sbSetupTailLocked uses as
// the tail's v0, same fpd-or-pd/10 selection rule) at >= 0.5 fpd — the
// near-miss population lives at 0.7-1.9 fpd, so the 1.5-2.0 range would
// have left most of it switched off. The tail's own 0.95 decay + 0.08
// end threshold scale the glide with the flick, like native; drags
// ending genuinely stationary (vfpd ~= 0) still get no tail. Start logs
// now carry v0=(fpd) so small tails are visible. Second hard switch
// removed in the same pass: the slow-drag amp was x1.75 for max|pd|<=10
// and x1.0 at 11 (a step DOWN in output while the finger speeds up,
// crossed constantly — 243+ amp log lines in that one window); it is
// now a linear taper x1.75 at max|pd|=0 -> x1.0 at max|pd|=14.
// v8.4.2 (Yuji 20:37: "速度でゲートするんじゃなくてスクロールに触れた
// 時にすぐ追従するようにするといいと思う"): the v8.4 cancel revert
// (Yuji 20:20) broke two-finger stop again — a finger placed to stop
// emits ONLY zero-delta events, which the v8.3 policy ignores.
// v8.4.2 implements the native model directly: while a tail runs, ANY
// real UC scroll event cancels it at first contact (reason=
// touch-follow for the zero-delta case, sp/deltas logged); the
// finger's own events then flow exactly as normal drags (hold =
// stays stopped, move = scroll follows the finger). No velocity or
// phase interpretation of "stop intent", no End frame, and the other
// v8.3.2 cancels (pointer-move / mouse-down / modifier-change) stay
// removed. Evidence (20:22-20:37 log, 207 tails): completed tails
// (49) saw ZERO real UC scroll events within 200ms after tail start
// — UC's own close event IS the tail trigger, so there are no
// same-swipe trailing artifacts to grace against (grace = none);
// the earliest zero-delta contact arrived +318ms; zero-delta UC
// events in the whole window were only sp=4 (the close, 335) and
// sp=8 (contact, 41); in the 20:31-20:37 test window 32 tails each
// received exactly one mid-tail sp=8 zero-delta event and ran on
// 53-1029ms past it (the reported "二本指で停止しない").
// v8.5 (native-model rebuild, per native-model-audit.md of the captured
// direct-Magic-Trackpad logs; Yuji: "本来それを目指してたんだから"):
// the three quantified approximations are replaced with the measured
// native model. (1) v0: was the LAST emitted event's fpd — on short /
// decimated flicks native v0 is 2.1-2.2x that (audit gap #1). Now a
// span-normalized rate over the last ~50ms of tracked touch events
// (sum of effective fpd / first->last span, per-17ms units, span
// trimmed to ~34ms when >3 events are in the window, capped at 1.5x
// the window's peak emitted rate as a rail against bunched emits).
// Validated against the audit's 5 reconstructed native tails
// (est/native): short flicks -10.3 -> 0.95, -7.4 -> 0.74 (last-event
// gave 0.48 / 0.45); dense swipes 19.6 -> 1.14, 18.6 -> 0.97, noisy
// -6.2 -> 1.24; mean |err| 0.144 vs 0.276 for last-event. Also the
// first posted tick now carries v0 itself (native mom=1 carries full
// v0); previously decay was applied before the first post (~6%
// under-delivery in the first 17ms). (2) Decay: was fixed 0.95/17ms
// at all velocities. Native per-tick ratio is velocity-banded (audit
// n=207: >5 -> 0.950, 2-5 -> 0.917, 0.5-2 -> 0.911 in fpd pairs; the
// pd-level reconstruction of the same tails gives 0.92-0.945 — the
// chosen smoothstep anchors sit inside both spreads: 0.920 @ |fpd| 0,
// 0.926 @ 2, 0.933 @ 3.5, 0.945 @ >=5). (3) End: was decay to
// max|fpd| < 0.08 (~0.9s spent below 0.8, a region native exits fast).
// Now: below max|fpd| 0.9 the tail enters the native creep regime —
// fixed ratio 0.94 (fitted from the pd-level creep stretches of the
// -10.3 / 18.6 tails: pd ratios ~0.93-0.94 while the fpd field reads
// ~0), floor max|fpd| < 0.10, creep cap 0.45s — then the zero-delta
// End. 2.5s backstop kept. Fitted result (120Hz algorithm, analytic):
// v0=19.6 -> total 3334 pd (native 3143, target +-10% OK), v0=10.3 ->
// 1667 pd (native 1801; geometric x0.81, target x0.80-0.87 OK) and
// duration 1.07s (native 1.20s OK); v0=19.6 duration 1.27s vs native
// 0.70s NOT matched — the two reference tails are mutually
// inconsistent under any single law (the 19.6 tail terminated at
// |fpd|=1.0 with zero creep while the 10.3 tail crept 0.64s; the
// chosen fit minimizes total-distance error across all 5 tails,
// mean 8.0%). Tail end logs now carry v0 + duration for direct
// native-vs-synth comparison. UNCHANGED: 120Hz pacing (Yuji's
// preferred deviation), touch-follow cancel, tapered amp,
// template-copy + IOHID sync, location overwrite, Caps/Fn + re-assert.

// v8.7.2 (Yuji 21:47: "二本指ずっと付けたまま速いスクロール→指付けた
// まま指を動かすのやめると少し動く。指ついたままだと止まって欲しい"):
// the 50ms SILENCE FALLBACK is REMOVED — tails now start ONLY on UC's
// own sp=4 closing event (trigger=close). Full-day log measurement
// (2026-12-21, all v8.x windows; 24,851 real UC events, 2,244 gestures
// segmented at 150ms gaps):
//  - sp=4 close is a reliable liftoff marker: 1,822/2,244 gestures
//    (81%) end with it (always last, always zero-delta), including
//    818/874 fast gestures (peak |fpd| >= 4, 93.6%); pre-close velocity
//    reaches 29.6 fpd, so closes DO arrive mid-flight.
//  - The other endings NEVER carry velocity: sp=8 endings (212) are
//    all zero-peak touch markers; sp=2 fade endings (210 + all 56
//    fast no-close gestures) decelerate to |fpd| ~= 0 with pd=(±1,±1)
//    creep before emission stops — max |fpd| in the final 34ms across
//    all 56 fast no-close gestures is 0.7, median 0.0. In the whole
//    day there is NOT ONE gesture whose emission cuts off mid-flight:
//    silence after a UC gesture means velocity already reached ~0
//    (fingers stopped, still down — or a zero-velocity liftoff, which
//    natively also produces no momentum).
//  - So every silence-fallback tail was manufactured motion: 148
//    started (1266 close vs 155 silence starts all day), median
//    estimated v0 0.81 fpd against a REAL end velocity of ~0.1 (the
//    estimator averages the decel window; since v8.6 it reads
//    delivered values, whose smoothing lag inflates it further).
//    Canonical case 21:43:00: drag decays pd -27 -> -1 (fpd -> 0),
//    no close, 54ms of silence -> fallback tail v0=1.377 gliding
//    ~0.5s / ~190pd with the fingers at rest. 114/148 were cancelled
//    by a subsequent real event (fingers still engaged); 34 ran to
//    natural end (pure phantom glide, totals to ~300pd). The v8.7
//    slow-drag tests made it worse: slow UC emit has 50-150ms gaps
//    MID-gesture (203 such gaps/day), so the fallback repeatedly
//    fired little tails inside continuous drags (120 of the 233
//    starts in the 21:27+ window were silence-triggered).
//  - Secondary suspect CLEARED: the smoothing residual after input
//    reaches ~0 is bounded by ~1 event at creep speed (~1-2pd
//    total, flushed on close or dropped on the next sp=1 reset);
//    it cannot produce 100-190pd glides. No filter change.
// FIX: the timer's silence branch no longer starts a tail; at >=50ms
// of silence it RETIRES the swipe (sbSynthDone=true, sbSwipeActive=
// false — the next real event re-arms via sbTrackSwipe exactly as
// before) and logs "momentum synth suppressed trigger=silence" when
// the estimated v0 would have passed the old gate, so the phantom
// cases stay countable. sbRequestTailFromClose now also retires +
// logs the skip when its gate fails (previously the swipe lingered
// for the fallback to re-judge), and start lines carry trigger=close.
// The needsClose machinery (fallback tails posting their own close)
// is deleted with its only caller. TRADEOFF, stated plainly: a
// hypothetical liftoff-at-speed whose close UC drops would now get
// no tail — 0 observed in 874 fast gestures, accepted. UNCHANGED:
// close-trigger tail itself (v0 estimator, gate, decay, creep end),
// smoothing, gains, touch-follow cancel, template/IOHID, Caps/Fn +
// re-assert, kill switch.
//
// v8.7.1 (Yuji 21:32: "ゆっくりスクロールでなめらかになる速度域と
// スクロール速度が０になる速度域がある"): the dead band is REAL and it
// is the v8.2-documented field-write trap — in the TAP REWRITE path.
// Both rewrite stages in the main callback (smoothing, gain) wrote
// DeltaAxis LAST (FixedPt -> PointDelta -> DeltaAxis). Writing
// DeltaAxis makes the system re-derive FixedPt := trunc(DeltaAxis)
// and PointDelta := 8 * DeltaAxis from it. Standalone setter test on
// this Mac (fresh event, fpd=0.5/pd=5, DA-last): read-back fpd=0.0,
// pd=0 — total annihilation; fpd=1.7/pd=17/d=1 -> fpd=1.0, pd=8.
// DA-first preserves everything. So every rewritten UC event since
// v8 was delivered with fpd := trunc(intended fpd), pd := 8*trunc:
// intended fpd in (0,1) -> delivered ZERO; [1,2) -> a constant 1.0;
// the "bands" Yuji felt are the integer boundaries of the post-gain
// fpd. v8.7 made it worse, not better: the smoothing stage rewrites
// EVERY slow-zone event, so the clobber became universal exactly in
// the regime v8.7 was polishing (pre-v8.7, mid-band events with
// ampMul == 1.0 escaped rewriting entirely). Offline reconstruction
// of the 21:28-21:32 window under the confirmed clobber model
// (sim validated 301/301 against the real smooth debug lines):
// delivered-zero fraction by local input speed — 0-0.5 fpd: 0.977
// (intended-zero 0.008), 0.5-1: 0.674, 1-1.5: 0.202, 1.5-2: 0.109;
// zero runs up to 7 events / ~100ms at intended fpd 0.7-0.97,
// clustered at 21:31-21:32 (Yuji's test). The v8.7 before/after
// metrics were computed on INTENDED values read inside the tap —
// the clobber lived downstream of every instrument we had. That
// blind spot is why this shipped.
// FIX: (1) both rewrite stages now write in the sbPostMomentum
// order — DeltaAxis FIRST, then FixedPt, then PointDelta last.
// (2) DeltaAxis itself is now native-shaped instead of trunc(fpd):
// native emits d != 0 on every moving slow event (measured on 1311
// native axis-events from the live log: d = sign * max(1,
// round(|fpd|)) matches 77% per-event; the remainder is the
// driver's internal line accumulation, not reproducible from emit
// alone — the load-bearing property is d != 0 whenever fpd != 0).
// (3) sbVerifyRewrite: a debug-gated read-back of the event fields
// AFTER writing, logging intended vs actual — the instrument whose
// absence let this survive eight versions. With the order fixed,
// the two-channel smoothing delivers exactly the values the v8.7
// sim validated (roughness 0.265, dropout 0/135 in production
// reconstruction), so no filter redesign was needed: the channels
// never diverged in intent, only in the write. Sum preservation,
// blend-out at >= 4 fpd, gain order, estimator basis, tails,
// touch-follow, Caps/Fn + re-assert: UNCHANGED.
//
// v8.7 (Yuji 21:17: fast swipes feel good and tracking sticks, but
// slow continuous two-finger scrolling is not smooth; his hypothesis:
// raw human finger motion is itself jerky and the native driver must
// be correcting it). Step-1 measurement (native Set A + live-log
// native vs UC slow steady segments, |fpd| <= 3, >= 300ms, matched
// speed): the naive version of the hypothesis is REFUTED for the pd
// channel — UC pd roughness 0.319 vs native 0.361 (UC is smoother),
// and event timing is identical (17ms median both, no bunching gap;
// UC actually has FEWER >= 25ms gaps). The real gap is in the fpd
// channel, the one apps consume as scrollingDelta: UC fpd is
// quantized to 0.1 steps and DROPS OUT — fpd == 0 while pd != 0 —
// on 38% of slow events vs native 27% (pooled; every subset agrees:
// live window 0.378 vs 0.278, 1927 set 0.406 vs 0.276), with dropout
// runs up to 13 consecutive events (~220ms of app-visible velocity
// silence while the finger keeps moving) vs native runs mostly 1-3
// (max 7). fpd zero share 0.42 vs 0.33; fpd roughness +8% / CV +8%
// pooled (same-session live roughness is equal, 0.552 vs 0.556 —
// the dropout is the robust difference). Whether the native driver
// "corrects the finger" cannot be proven from emit alone (the
// finger itself is never observed), but its emit IS measurably
// better populated in fpd at matched speed, and that population is
// what v8.7 replicates. Also measured: our own taper keys its gain
// on instantaneous |pd|, so in the slow zone the gain itself
// wobbles (mean x1.43, per-event sd 0.22 ≈ ±15%); smoothing BEFORE
// the gain stage damps that too (the taper key is read from the
// smoothed pd).
// Design: per-axis cumulative redistribution in the UC touch path,
// BEFORE the taper/prog gain stage. Input displacement per event =
// effective fpd (the existing sbEndVelFpd selection rule) for the
// fpd channel, and the raw integer stream for the pd channel; both
// share one catch-up rate gamma = 1 - w*(1-beta), beta = 0.5, with
// w = 1 - smoothstep(2, 4, key fpd): full strength in the slow zone,
// exactly 0 (bit-identical pass-through) at key >= 4 fpd, no
// switching step. Cout += gamma*(Cin - Cout) per event; the emitted
// delta is the increment of Cout (pd via cumulative rounding, like
// the tail accumulator). Mean added lag at full blend =
// (1-beta)/beta = 1 event (~17ms). Sum preservation is EXACT per
// gesture per channel: the pending residual (Cin - Cout, bounded by
// ~1 slow event's delta) is flushed onto the gesture's own closing
// event (raw zero-delta sp=4 — delivered carrying the residual as
// its delta, tracked like any touch event; the tail trigger then
// runs on raw values as before). Within a ~100ms window the
// displacement can shift by the running residual (offline sim on
// 75 live UC slow segments: median |window sum error| 0.36 fpd,
// p90 1.16) — it arrives <= 1-2 events late, never lost. Offline
// sim of the full chain (smooth -> gain) on those 75 segments:
// delivered fpd roughness 0.552 -> 0.247 (native pooled 0.518),
// CV 1.033 -> 0.599 (native 0.962), dropout 0.362 -> 0.000, zero
// share 0.400 -> 0.001. Fast region (|fpd| >= 4) per-event
// deviation from raw: median 0.000 (pass-through), p90 0.91 fpd =
// the bounded residual catch-up landing on the first fast event.
// The v0 estimator keeps reading post-smoothing post-gain
// delivered values (v8.6 decision). Debug: with the
// scrollbridge.debug file present, "smooth #N in=/out=/w=/g=/
// resid=" lines (first 300, then every 50th) plus "smooth flush"
// lines; scrollamp lines gain an sm= marker. Smoothing state
// resets on sender change, sp=1, or a >150ms event gap (a reset
// with pending residual loses <= ~0.5 fpd ≈ 5pt — bounded, noted).
// Tail behavior, touch-follow, template/IOHID sync, Caps/Fn +
// re-assert: UNCHANGED.

// v8.6 (polish toward native feel; Yuji 20:58: "純正と似たような追従と
// スクロール感なんだけど、純正の方が追従が早かったりスクロールがなめらか"):
// two approximation tracks on top of the v8.5 native-model tail (tail
// behavior itself UNCHANGED). Track A — touch-phase progressive gain.
// Fitted offline against the captured native touch sequences (1927
// scrollx-verified + live-log sender-verified: 13 native swipes vs 68
// UC): binned rising-phase step ratios are ALREADY close (weighted L1
// 0.289 with no gain), so this is a mild bend, not a reshape — the best
// grid fit (v_lo/v_hi/cap/power over step-ratio distance) was fpd 1.4 /
// 16 / x1.30 / linear, improving the distance only to 0.271. Applied
// as a scalar on max|pd| (pd ≈ fpd x10): x1.00 at |pd|<=14, linear to
// x1.30 at |pd|>=160, multiplied with the UNCHANGED v8.4.1 taper
// (which alone governs |pd|<=14, where prog is exactly 1.0 — precision
// work is untouched). The largest measured native-vs-UC gap is NOT
// shape but initial response (mean rate of the first 3 touch events:
// native 1.59 vs UC 0.87 fpd) — a static gain keyed on instantaneous
// rate cannot close that (the early events are small by definition);
// it is iPadOS emit shaping + UC transport, i.e. the latency floor.
// ESTIMATOR DECISION: sbTrackSwipe now reads POST-GAIN deltas (the
// values actually delivered to apps). Rationale: the tail must
// continue the motion the screen actually performed, and the v8.5 v0
// estimator was calibrated on native EMITTED rates — which are the
// native driver's POST-gain values; our delivered (post-gain) stream
// is the exact analog. (Pre-v8.6 the taper zone was tracked pre-amp;
// the taper is part of our driver gain, so post-gain is the
// consistent basis across both gain components.) Track B — pacing
// experiment: 240Hz posts (tick 4.167ms) vs the v8.3-v8.5 120Hz,
// measured on synthseen arrival intervals + end-line stats (a tight30
// metric, |dt-target| <= 30% of target, is added — within3ms is
// meaningless at a 4.17ms target); the timer poll tightens 2ms -> 1ms
// so deadline lateness stays well under the tick. Whichever pacing
// measures smoother is the one that ships; see the startup log line.

let logPath = NSString(string: "~/Library/Logs/syskey-probe.log").expandingTildeInPath
let fmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()
let logLock = NSLock()
func log(_ s: String) {
    logLock.lock()
    defer { logLock.unlock() }
    let line = "\(fmt.string(from: Date())) \(s)\n"
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else { try? line.write(toFile: logPath, atomically: true, encoding: .utf8) }
}

let MAGIC: Int64 = 0xCA95B21D
// v10-prod (2026-12-22, Yuji decision): PRODUCTION mode. The v9 gesture probe
// concluded (scripted test 2026-12-21: no separable Mac-side signature for
// 3/4-finger gestures or pinch/spread over UC), so all probe-only machinery is
// OFF: no listen-only probe tap (g9 full-dump logging), no NSEvent gesture
// monitor, no per-event scroll/scrollamp/scrollx logging. What remains is the
// production behavior only: Caps toggle (press-trigger, TIS + kana/eisu +
// re-assert) and scrollbridge v8.7.2. Flip to true to re-enable probing.
let probeEnabled = false
var scrollCount: Int64 = 0
var mainTapPort: CFMachPort? = nil
var probeTapPort: CFMachPort? = nil
var nsMonitor: Any? = nil
var otherCounts: [UInt32: Int] = [:]
var probeWindowStart = Date()
var probeWindowLogged: [UInt32: Int] = [:]

func probeDetailAllowed(_ raw: UInt32) -> Bool {
    // Rolling throttle: at most 120 detail lines per event type per minute window.
    let now = Date()
    if now.timeIntervalSince(probeWindowStart) >= 60 {
        probeWindowStart = now
        probeWindowLogged = [:]
    }
    let c = probeWindowLogged[raw] ?? 0
    if c < 120 { probeWindowLogged[raw] = c + 1; return true }
    return false
}
// v9-gesture-probe (LOG-ONLY): global incrementing index for the g9 line
// family in the probe tap, so bursts can be aligned to the user's timed
// gesture script; plus a per-type detail cap counter for dragged events.
var g9Index: Int64 = 0
var g9DragLogged: [UInt32: Int] = [:]
var moveCount: Int = 0
var fnWasOn = false
var fnToggled = false
var lastToggle = Date.distantPast
var suppressGlobeUntil = Date.distantPast
var suppressFnUntil = Date.distantPast
var toggleSeq: Int64 = 0

// MARK: - v8 scrollbridge (UC scroll: slow-drag amplification + momentum synthesis)

let sbOffPath = NSString(string: "~/Applications/syskey-probe/scrollbridge.off").expandingTildeInPath
let sbSenderThreshold: Int64 = 1 << 40 // UC sender ≈ 52-bit; native Magic Trackpad sender = 4295322428 (33-bit)
var sbNativeSenders: Set<Int64> = [] // learned: any sender that ever emits momentumPhase != 0 (main-tap thread only)
var scrollAmpCount: Int64 = 0
let sbLock = NSLock()
var sbLastTime: Date? = nil
var sbLastPd1: Int64 = 0
var sbLastPd2: Int64 = 0
var sbLastFpd1: Double = 0
var sbLastFpd2: Double = 0
var sbLastSender: Int64 = 0
var sbSwipeActive = false
var sbSynthDone = true
var sbTailActive = false
// v8.2 tail state: velocity lives in FixedPt units as Double (fractional);
// pointDelta is derived through a cumulative-rounding accumulator so the
// integer steps average the true fractional rate instead of staircasing.
var sbTailVFpd1: Double = 0
var sbTailVFpd2: Double = 0
var sbTailCum1: Double = 0
var sbTailCum2: Double = 0
var sbTailEmitted1: Int64 = 0
var sbTailEmitted2: Int64 = 0
var sbTailStart = Date.distantPast
var sbTailTicks: Int = 0
var sbTailSum1: Double = 0
var sbTailSum2: Double = 0
var sbTailSender: Int64 = 0
var sbTailGen: Int64 = 0 // v8.3.3: bumped on tail setup and on cancel; the timer drops posts collected under a stale generation
var sbTailV01: Double = 0 // v8.5: v0 as estimated at setup (carried into the end summary)
var sbTailV02: Double = 0
var sbTailCreeping = false // v8.5: native creep regime (below max|fpd| 0.9)
var sbTailCreepStart = Date.distantPast
var sbTailNextPost: UInt64 = 0 // mach-absolute deadline for the next momentum post
var sbTailLastPostMach: UInt64 = 0
var sbIntCount: Int = 0
var sbIntSum: Double = 0
var sbIntMin: Double = 0
var sbIntMax: Double = 0
var sbDebug = false
let sbDebugPath = NSString(string: "~/Applications/syskey-probe/scrollbridge.debug").expandingTildeInPath

// v8.3: 120Hz oversampled pacing. Velocity stays expressed per-17ms (native
// cadence); each 8.33ms tick decays by 0.95^(8.33/17) and travels v*10*(8.33/17).
// v8.6 Track B: sbTickMs becomes a var so the 240Hz experiment is a
// one-line change; the shipped value is decided by measurement (see the
// v8.6 header). 240Hz candidate: 25/6 = 4.167ms.
var sbTickMs: Double = 25.0 / 6.0 // 4.167ms (240Hz) — v8.6 Track B candidate
let sbTickTravel: Double = (25.0 / 6.0) / 17.0 // ≈0.2451 at 240Hz

// v8.5 decay law (native model, see header): the per-17ms ratio is a
// smooth function of the current |fpd| — smoothstep interpolation
// between measured anchors (audit fpd-pair bands 0.911/0.917/0.950;
// pd-level reconstruction of the same tails 0.92-0.945 — anchors sit
// inside both spreads), so there are no steps and no new switching
// feel. Per-tick ratio at the 120Hz cadence is r^(tickMs/17).
func sbDecayRatio(_ v: Double) -> Double {
    let anchors: [(x: Double, r: Double)] = [(0.0, 0.920), (2.0, 0.926), (3.5, 0.933), (5.0, 0.945)]
    let x = abs(v)
    if x <= anchors[0].x { return anchors[0].r }
    for i in 1..<anchors.count {
        if x <= anchors[i].x {
            let (x0, r0) = anchors[i - 1]
            let (x1, r1) = anchors[i]
            var u = (x - x0) / (x1 - x0)
            u = u * u * (3.0 - 2.0 * u) // smoothstep
            return r0 + (r1 - r0) * u
        }
    }
    return anchors[anchors.count - 1].r
}
// v8.5 creep regime (native end behavior): below max|fpd| 0.9 the
// native driver's fpd field reads ~0 while pd keeps decaying at
// ~0.93-0.94 per 17ms; the tail ends at max|fpd| < 0.10 or after
// 0.45s of creep, then posts the zero-delta End.
let sbCreepEnterFpd: Double = 0.9
let sbCreepRatio: Double = 0.94
let sbCreepFloorFpd: Double = 0.10
let sbCreepMaxSec: Double = 0.45
var sbIntWithin: Int = 0 // post intervals within ±3ms of sbTickMs
var sbIntWithinTight: Int = 0 // v8.6: post intervals within ±30% of target (comparable across 120/240Hz)

// v8.4.1: tail-start gate on the effective end velocity (FixedPt, per-17ms
// units) at >= 0.5 — kept in v8.5, but applied to the ESTIMATED v0
// (sbEstimateV0 below). sbEndVelFpd() is the per-event selection rule
// (trust fpd unless it looks absent — near zero while pd is not — else
// pd/10) and the estimator's fallback. Call with sbLock held.
let sbMinTailVelFpd: Double = 0.5
func sbEndVelFpd() -> (Double, Double) {
    let v1 = abs(sbLastFpd1) >= abs(Double(sbLastPd1)) / 20.0 ? sbLastFpd1 : Double(sbLastPd1) / 10.0
    let v2 = abs(sbLastFpd2) >= abs(Double(sbLastPd2)) / 20.0 ? sbLastFpd2 : Double(sbLastPd2) / 10.0
    return (v1, v2)
}

// v8.6 Track A progressive gain (fit basis in the v8.6 header):
// scalar on max|pd|, applied to both axes so direction is preserved.
// x1.00 at |pd| <= 14 (exactly the taper zone — bottom end unchanged),
// linear to the x1.30 cap at |pd| >= 160 (fpd ≈ 16 = the fit's v_hi;
// pd ≈ fpd x10 at UC's ~17ms emit cadence).
func sbProgGain(_ ampMax: Int64) -> Double {
    if ampMax <= 14 { return 1.0 }
    let u = min(1.0, Double(ampMax - 14) / 146.0)
    return 1.0 + 0.30 * u
}

// v8.7 smoothing stage (design + measurements in the v8.7 header).
// State is touched ONLY from the main tap callback (same access
// pattern as scrollAmpCount) — no lock. Per-axis cumulative
// redistribution: the fpd channel accumulates the EFFECTIVE
// displacement (the sbEndVelFpd selection rule), the pd channel its
// own integer stream; both share one catch-up rate gamma so their
// step patterns stay correlated. Each channel's per-gesture sum is
// preserved exactly — the undelivered remainder sits in
// (Cin - Cout) and is flushed onto the closing event.
var sbSmSender: Int64 = 0
var sbSmLastTime: Date? = nil
var sbSmOn = false
var sbSmCinF1 = 0.0, sbSmCinF2 = 0.0   // cumulative effective fpd in
var sbSmCoutF1 = 0.0, sbSmCoutF2 = 0.0 // cumulative effective fpd out
var sbSmCinP1 = 0.0, sbSmCinP2 = 0.0   // cumulative pd in (sums of integers, kept as Double)
var sbSmCoutP1 = 0.0, sbSmCoutP2 = 0.0 // cumulative pd out (pre-rounding)
var sbSmEmitP1: Int64 = 0, sbSmEmitP2: Int64 = 0 // cumulative pd actually emitted (rounded)
var sbSmCount: Int64 = 0

func sbSmoothReset() {
    sbSmCinF1 = 0; sbSmCinF2 = 0; sbSmCoutF1 = 0; sbSmCoutF2 = 0
    sbSmCinP1 = 0; sbSmCinP2 = 0; sbSmCoutP1 = 0; sbSmCoutP2 = 0
    sbSmEmitP1 = 0; sbSmEmitP2 = 0
    sbSmOn = false
}

// Returns the smoothing stage's output (pd1, pd2, fpd1, fpd2) for
// this event, or nil for pass-through (deliver the raw event
// bit-identical). Runs BEFORE the gain stage; the caller rewrites
// the event with the returned values when non-nil.
func sbSmoothTouch(pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double, sp: Int64, sender: Int64) -> (pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double)? {
    let now = Date()
    if sender != sbSmSender || sp == 1 || (sbSmLastTime != nil && now.timeIntervalSince(sbSmLastTime!) > 0.150) {
        sbSmoothReset()
        sbSmSender = sender
    }
    sbSmLastTime = now
    if sbSmCount % 200 == 0 { sbDebug = FileManager.default.fileExists(atPath: sbDebugPath) }
    // Closing event (raw zero deltas + sp=4): flush the pending
    // residual onto it — it is a real delivered event of this
    // gesture — then reset. Keeps per-gesture sums exact.
    if pd1 == 0 && pd2 == 0 && fpd1 == 0 && fpd2 == 0 && sp == 4 {
        if sbSmOn {
            let rf1 = sbSmCinF1 - sbSmCoutF1, rf2 = sbSmCinF2 - sbSmCoutF2
            let rp1 = Int64(sbSmCinP1.rounded()) - sbSmEmitP1
            let rp2 = Int64(sbSmCinP2.rounded()) - sbSmEmitP2
            sbSmoothReset()
            if rf1 != 0 || rf2 != 0 || rp1 != 0 || rp2 != 0 {
                if sbDebug { log("smooth flush resid fpd=(\(String(format: "%.3f", rf1)),\(String(format: "%.3f", rf2))) pd=(\(rp1),\(rp2))") }
                return (rp1, rp2, rf1, rf2)
            }
        }
        return nil
    }
    // Effective displacement per axis (existing selection rule:
    // trust fpd unless it looks absent — near zero while pd is
    // not — else pd/10). This is what fills UC's fpd dropouts:
    // an event with fpd=0 but pd=2 contributes 0.2, not 0.
    let e1 = abs(fpd1) >= abs(Double(pd1)) / 20.0 ? fpd1 : Double(pd1) / 10.0
    let e2 = abs(fpd2) >= abs(Double(pd2)) / 20.0 ? fpd2 : Double(pd2) / 10.0
    let key = max(abs(e1), abs(e2))
    var w = 1.0
    if key >= 4.0 { w = 0.0 } else if key > 2.0 {
        let u = (key - 2.0) / 2.0
        w = 1.0 - u * u * (3.0 - 2.0 * u) // smoothstep blend — no switching step
    }
    if w <= 0.0 && !sbSmOn { return nil } // fast regime: bit-identical pass-through
    let gamma = 1.0 - w * 0.5 // beta = 0.5 at full blend (mean lag 1 event ≈ 17ms)
    sbSmCinF1 += e1; sbSmCinF2 += e2
    sbSmCinP1 += Double(pd1); sbSmCinP2 += Double(pd2)
    let pf1 = sbSmCoutF1, pf2 = sbSmCoutF2
    sbSmCoutF1 += gamma * (sbSmCinF1 - sbSmCoutF1)
    sbSmCoutF2 += gamma * (sbSmCinF2 - sbSmCoutF2)
    sbSmCoutP1 += gamma * (sbSmCinP1 - sbSmCoutP1)
    sbSmCoutP2 += gamma * (sbSmCinP2 - sbSmCoutP2)
    let o1 = sbSmCoutF1 - pf1, o2 = sbSmCoutF2 - pf2
    let op1 = Int64(sbSmCoutP1.rounded()) - sbSmEmitP1
    let op2 = Int64(sbSmCoutP2.rounded()) - sbSmEmitP2
    sbSmEmitP1 += op1; sbSmEmitP2 += op2
    sbSmOn = w > 0.0 // gamma == 1 (w == 0) => Cout == Cin, nothing left pending
    sbSmCount += 1
    if sbDebug && (sbSmCount <= 300 || sbSmCount % 50 == 0) {
        log("smooth #\(sbSmCount) in=(\(String(format: "%.3f", e1)),\(String(format: "%.3f", e2))) out=(\(String(format: "%.3f", o1)),\(String(format: "%.3f", o2))) pd=(\(op1),\(op2)) w=\(String(format: "%.2f", w)) g=\(String(format: "%.2f", gamma)) resid=(\(String(format: "%.3f", sbSmCinF1 - sbSmCoutF1)),\(String(format: "%.3f", sbSmCinF2 - sbSmCoutF2)))")
    }
    return (op1, op2, o1, o2)
}

// v8.7.1: native-shaped DeltaAxis (line delta) for a delivered fpd
// value. The native driver emits d != 0 on EVERY slow event whose
// fpd != 0 (live-log measurement in the v8.7.1 header); trunc(fpd)
// — what both rewrite stages used before — emits d == 0 for the
// entire sub-1.0 band. Rule: d = 0 iff fpd == 0, else
// sign(fpd) * max(1, round(|fpd|)).
func sbLineDelta(_ f: Double) -> Int64 {
    if f == 0 { return 0 }
    let r = Int64(abs(f).rounded())
    return (f < 0 ? -1 : 1) * max(1, r)
}

var sbRewriteCount: Int64 = 0
func sbVerifyRewrite(_ event: CGEvent, pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double, d1: Int64, d2: Int64) {
    // v8.7.1 verification instrument (debug-file gated, sbDebug):
    // read the fields back AFTER writing them and log intended vs
    // actual. The DeltaAxis-last clobber survived eight versions
    // because every instrument read values inside the tap BEFORE
    // the write; this one reads the real event object after it.
    if !sbDebug { return }
    sbRewriteCount += 1
    if sbRewriteCount > 100 && sbRewriteCount % 200 != 0 { return }
    let rp1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
    let rp2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
    let rf1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
    let rf2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
    let rd1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    let rd2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
    let ok = rp1 == pd1 && rp2 == pd2 && rd1 == d1 && rd2 == d2 && abs(rf1 - fpd1) < 0.0005 && abs(rf2 - fpd2) < 0.0005
    log("rewrite #\(sbRewriteCount) \(ok ? "OK" : "MISMATCH") intent pd=(\(pd1),\(pd2)) fpd=(\(String(format: "%.3f", fpd1)),\(String(format: "%.3f", fpd2))) d=(\(d1),\(d2)) read pd=(\(rp1),\(rp2)) fpd=(\(String(format: "%.3f", rf1)),\(String(format: "%.3f", rf2))) d=(\(rd1),\(rd2))")
}

// v8.5 v0 estimation (native model): the native driver's v0 is a
// release-velocity estimate over the final stretch of the touch, NOT
// the last emitted event — on short/decimated flicks it reaches
// 2.1-2.2x the last emitted fpd (audit gap #1). From the emitted
// stream the recoverable approximation is a span-normalized rate over
// the last ~50ms of tracked (non-zero) touch events: sum of effective
// fpd / first->last span, expressed per-17ms. The span is trimmed to
// ~34ms when more than 3 events are in the window (late-accelerating
// flicks are diluted by their slow start), and the estimate is capped
// at 1.5x the window's peak emitted rate per axis as a rail against
// bunched/paired emits collapsing the span. Validated on the audit's
// 5 native tails — see the v8.5 header for the numbers. History is
// appended by sbTrackSwipe (effective fpd, same selection rule as
// sbEndVelFpd) and reset on a >150ms emit gap (new swipe). Call with
// sbLock held.
var sbHist: [(t: Date, f1: Double, f2: Double)] = []
func sbEstimateV0() -> (Double, Double) {
    let fallback = sbEndVelFpd()
    guard let last = sbHist.last else { return fallback }
    var win = sbHist.filter { last.t.timeIntervalSince($0.t) <= 0.050 }
    while win.count > 3, let first = win.first, last.t.timeIntervalSince(first.t) > 0.034 {
        win.removeFirst()
    }
    guard win.count >= 2, let first = win.first else { return fallback }
    let spanMs = last.t.timeIntervalSince(first.t) * 1000.0
    guard spanMs >= 4.0 else { return fallback }
    var s1 = 0.0, s2 = 0.0, p1 = 0.0, p2 = 0.0
    for e in win {
        s1 += e.f1; s2 += e.f2
        p1 = max(p1, abs(e.f1)); p2 = max(p2, abs(e.f2))
    }
    var v1 = s1 / spanMs * 17.0
    var v2 = s2 / spanMs * 17.0
    if p1 > 0 && abs(v1) > 1.5 * p1 { v1 = (v1 < 0 ? -1.5 : 1.5) * p1 }
    if p2 > 0 && abs(v2) > 1.5 * p2 { v2 = (v2 < 0 ? -1.5 : 1.5) * p2 }
    if s1 == 0 { v1 = fallback.0 }
    if s2 == 0 { v2 = fallback.1 }
    return (v1, v2)
}

// v8.3: template event (copy of the last real UC scroll event of the swipe).
var sbTemplate: CGEvent? = nil
var sbTemplateSender: Int64 = 0
var sbIohidSynthLogged = false
var sbIohidProbeCount = 0

// v8.3: IOHIDEvent SPI via dlsym (trial-verified present in SkyLight /
// RTLD_DEFAULT on this Mac; CGEventSetIOHIDEvent does NOT exist, so sync
// goes through the event's own attached IOHIDEvent obtained by Copy).
typealias SbCopyIOHIDFn = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
typealias SbSetFloatFn = @convention(c) (UnsafeMutableRawPointer, UInt32, Double) -> Void
typealias SbGetFloatFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Double
let sbCopyIOHIDFn: SbCopyIOHIDFn? = {
    if let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventCopyIOHIDEvent") {
        return unsafeBitCast(p, to: SbCopyIOHIDFn.self)
    }
    return nil
}()
let sbSetFloatFn: SbSetFloatFn? = {
    if let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOHIDEventSetFloatValue") {
        return unsafeBitCast(p, to: SbSetFloatFn.self)
    }
    return nil
}()
let sbGetFloatFn: SbGetFloatFn? = {
    if let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOHIDEventGetFloatValue") {
        return unsafeBitCast(p, to: SbGetFloatFn.self)
    }
    return nil
}()
// IOHIDEventField for scroll: (kIOHIDEventTypeScroll=6)<<16 | axis (X=0, Y=1)
let sbHidScrollX: UInt32 = (6 << 16) | 0
let sbHidScrollY: UInt32 = (6 << 16) | 1

func sbIOHIDEvent(of e: CGEvent) -> UnsafeMutableRawPointer? {
    guard let f = sbCopyIOHIDFn else { return nil }
    return f(Unmanaged.passUnretained(e).toOpaque())
}

func sbStoreTemplate(_ event: CGEvent, sender: Int64) {
    guard let c = event.copy() else { return }
    sbLock.lock()
    sbTemplate = c
    sbTemplateSender = sender
    sbLock.unlock()
}

// v8.3.1 vsync phase anchor (see header): CVDisplayLink callbacks are too
// sparse in this CLI process to drive posts directly, but each one carries
// a real vsync hostTime; the nominal period is a stable rational, so the
// grid anchor + k*period stays phase-locked to the display for the whole
// duration of a tail. sbTailTickMs is chosen per tail: frame period in
// frame mode, sbTickMs (8.33ms oversample) in fallback mode.
// v8.4: the anchor code still runs (and logs the nominal period), but
// sbSetupTailLocked never selects frame mode anymore — sbTailTickMs is
// always sbTickMs. sbNextFrameBoundary is retained for the record.
var sbDisplayLink: CVDisplayLink? = nil
let sbVsyncLock = NSLock()
var sbVsyncAnchor: UInt64 = 0 // mach ticks of a real vsync
var sbVsyncPeriodTicks: UInt64 = 0
var sbFrameMs: Double = 16.667
var sbTailTickMs: Double = sbTickMs // follows the pacing selection (v8.6: sbTickMs)
var sbTailFrameMode = false

func sbNextFrameBoundary(after t: UInt64) -> UInt64? {
    sbVsyncLock.lock()
    let anchor = sbVsyncAnchor
    let period = sbVsyncPeriodTicks
    sbVsyncLock.unlock()
    guard anchor != 0, period != 0 else { return nil }
    if t <= anchor { return anchor &+ period }
    let k = (t &- anchor) / period &+ 1
    return anchor &+ k &* period
}

let sbVsyncCallback: CVDisplayLinkOutputCallback = { _, _, inOutputTime, _, _, _ in
    sbVsyncLock.lock()
    sbVsyncAnchor = inOutputTime.pointee.hostTime
    sbVsyncLock.unlock()
    return kCVReturnSuccess
}

// mach_absolute_time helpers for deadline pacing (immune to GCD coalescing).
var sbTimebase: mach_timebase_info_data_t = {
    var t = mach_timebase_info_data_t()
    mach_timebase_info(&t)
    return t
}()
func sbMsToTicks(_ ms: Double) -> UInt64 {
    return UInt64(ms * 1_000_000.0 * Double(sbTimebase.denom) / Double(sbTimebase.numer))
}
func sbTicksToMs(_ ticks: UInt64) -> Double {
    return Double(ticks) * Double(sbTimebase.numer) / Double(sbTimebase.denom) / 1_000_000.0
}
let sbOffLock = NSLock()
var sbOffLastCheck = Date.distantPast
var sbOff = false

func sbRefreshKillSwitch() -> Bool {
    sbOffLock.lock()
    if Date().timeIntervalSince(sbOffLastCheck) >= 1.0 {
        sbOffLastCheck = Date()
        let exists = FileManager.default.fileExists(atPath: sbOffPath)
        if exists != sbOff {
            sbOff = exists
            log(exists ? "scrollbridge OFF (kill switch file present)" : "scrollbridge ON (kill switch removed)")
        }
    }
    let v = sbOff
    sbOffLock.unlock()
    return v
}

func sbTrackSwipe(pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double, sender: Int64) {
    sbLock.lock()
    let now = Date()
    // v8.5: keep a short history of effective fpd for the v0 estimator.
    // A >150ms emit gap means a new swipe — drop the old history.
    if let lt = sbLastTime, now.timeIntervalSince(lt) > 0.150 { sbHist.removeAll() }
    let ef1 = abs(fpd1) >= abs(Double(pd1)) / 20.0 ? fpd1 : Double(pd1) / 10.0
    let ef2 = abs(fpd2) >= abs(Double(pd2)) / 20.0 ? fpd2 : Double(pd2) / 10.0
    sbHist.append((t: now, f1: ef1, f2: ef2))
    while let first = sbHist.first, now.timeIntervalSince(first.t) > 0.300 { sbHist.removeFirst() }
    sbLastTime = now
    sbLastPd1 = pd1; sbLastPd2 = pd2
    sbLastFpd1 = fpd1; sbLastFpd2 = fpd2
    sbLastSender = sender
    sbSwipeActive = true
    sbSynthDone = false
    sbLock.unlock()
}

func sbCancelTail(reason: String, detail: String = "") {
    // v8.4 cancel policy (Yuji 20:20, v8.3 style): cancelling just stops
    // the tail — NO momentum End frame is posted here (that was v8.3.3;
    // when a new scroll takes over, an End frame from us competes with
    // the new gesture). The generation bump stays purely as stray-post
    // suppression: the timer drops any posts it collected before this
    // cancel (see sbTimerTick).
    // v8.4.2: reason=touch-follow (zero-delta UC contact) passes the
    // triggering event's sp in detail; see the scroll branch.
    sbLock.lock()
    let was = sbTailActive
    if was {
        sbTailActive = false
        sbTailGen += 1
    }
    sbLock.unlock()
    if was {
        log("momentum synth cancelled reason=\(reason)\(detail.isEmpty ? "" : " \(detail)")")
    }
}

// (v8.4: the v8.3.2 pointer-movement cancellation — sbNotePointerMove and
// its sbMoveLast/sbMoveAccum state — is removed entirely; see the v8.4
// cancel-policy header note.)

func sbPostMomentum(phase: Int64, pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double, sender: Int64, scrollPhase: Int64, field100: Int64) {
    // v8.3 (Mos method): start from a copy() of the swipe's last real UC event
    // so all opaque fields — and any attached IOHIDEvent — survive. Fall back
    // to a fresh event only if no template was captured.
    var e: CGEvent? = nil
    sbLock.lock(); let tpl = sbTemplate; sbLock.unlock()
    if let tpl = tpl, let c = tpl.copy() { e = c }
    if e == nil {
        let src = CGEventSource(stateID: .privateState)
        e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                    wheel1: 0, wheel2: 0, wheel3: 0)
    }
    guard let ev = e else { return }
    // v8.2 write order (Scroll Reverser's documented trap): writing DeltaAxis
    // makes macOS re-derive PointDelta (x8) and FixedPt (x1) from it, so
    // DeltaAxis MUST be written first, then FixedPt, then PointDelta last.
    ev.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(fpd1)) // d = trunc(fpd), as in native logs
    ev.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(fpd2))
    ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fpd1)
    ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fpd2)
    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: pd1)
    ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: pd2)
    ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    ev.setIntegerValueField(CGEventField(rawValue: 99)!, value: scrollPhase) // ScrollPhase: 4 on the closing event, 0 during momentum (native)
    ev.setIntegerValueField(CGEventField(rawValue: 100)!, value: field100) // 1 during native momentum, 0 on the final End event
    ev.setIntegerValueField(CGEventField(rawValue: 123)!, value: phase) // momentumPhase
    if sender != 0 { ev.setIntegerValueField(CGEventField(rawValue: 87)!, value: sender) } // keep UC sender identity
    ev.setIntegerValueField(.eventSourceUserData, value: MAGIC)
    // Fresh timestamp (template copies carry the swipe's stale one).
    ev.timestamp = UInt64(Double(mach_absolute_time()) * Double(sbTimebase.numer) / Double(sbTimebase.denom))
    // v8.3.2 regression fix (pointer sticks at the scroll spot): template
    // copies also carry the swipe's FROZEN pointer location, and posting
    // ~60 events/sec at HID level with that stale location (and the UC
    // sender ID) made the pointer catch where the swipe happened. Always
    // post at the CURRENT pointer location.
    if let cur = CGEvent(source: nil) { ev.location = cur.location }
    // v8.3 IOHIDEvent sync LAST (after all CG writes): if the template carried
    // an IOHIDEvent, mirror the tick's FixedPt deltas into its ScrollY (axis1)
    // / ScrollX (axis2) floats, the layer WebKit/Chromium-adjacent consumers
    // may read instead of the CG fields.
    if let hid = sbIOHIDEvent(of: ev) {
        if let setf = sbSetFloatFn {
            setf(hid, sbHidScrollY, fpd1)
            setf(hid, sbHidScrollX, fpd2)
        }
        if !sbIohidSynthLogged {
            sbIohidSynthLogged = true
            log("synth iohid=present (template carried IOHIDEvent, ScrollY/X synced to fpd)")
        }
        Unmanaged<AnyObject>.fromOpaque(hid).release()
    } else if !sbIohidSynthLogged {
        sbIohidSynthLogged = true
        log("synth iohid=absent (template event has NO IOHIDEvent)")
    }
    ev.post(tap: CGEventTapLocation(rawValue: 0)!)
}

// Sets up tail state from the last tracked swipe velocity. Call with sbLock held.
func sbSetupTailLocked() {
    sbTailActive = true
    sbTailGen += 1
    sbSynthDone = true
    sbSwipeActive = false
    sbTailStart = Date()
    sbTailTicks = 0
    sbTailCreeping = false
    sbTailCreepStart = Date.distantPast
    sbTailSum1 = 0; sbTailSum2 = 0
    sbTailCum1 = 0; sbTailCum2 = 0
    sbTailEmitted1 = 0; sbTailEmitted2 = 0
    // Velocity in FixedPt units (fractional), per-17ms. v8.5: v0 is the
    // span-normalized estimate over the touch's final ~50ms
    // (sbEstimateV0), NOT the last event's fpd — the same value the
    // tail-start gates checked, so gate value == v0 by construction.
    let ev0 = sbEstimateV0()
    sbTailVFpd1 = ev0.0
    sbTailVFpd2 = ev0.1
    sbTailV01 = ev0.0
    sbTailV02 = ev0.1
    sbTailSender = sbLastSender
    sbIntCount = 0; sbIntSum = 0; sbIntMin = 0; sbIntMax = 0; sbIntWithin = 0; sbIntWithinTight = 0
    sbIohidSynthLogged = false
    sbDebug = FileManager.default.fileExists(atPath: sbDebugPath)
    let now = mach_absolute_time()
    sbTailLastPostMach = now
    // Pacing: ALWAYS the oversample grid at sbTickMs (v8.3-v8.5:
    // 120Hz; v8.6 Track B: 240Hz candidate — see the v8.6 header).
    // First post ~2 ticks out, matching the native close->momentum
    // gap ~19ms at 120Hz (~8ms at 240Hz, still inside the native
    // 0-19ms range). The v8.3.1 frame-locked mode stays disabled per
    // Yuji's verdict (see the v8.4 header note): the vsync anchor
    // machinery still runs and logs, but posts are never locked to
    // the 16.668ms frame grid. (v8.7.2: tails start ONLY from the
    // close trigger — the silence fallback that needed its own posted
    // closing event is gone; see the v8.7.2 header.)
    sbTailFrameMode = false
    sbTailTickMs = sbTickMs
    sbTailNextPost = now &+ sbMsToTicks(sbTickMs * 2)
}

func sbEndSummary() -> String {
    // v8.5: carry v0 + duration so synth tails can be compared against
    // the captured native tails (total / duration per v0 class).
    var s = "momentum synth end v0=(\(String(format: "%.3f", sbTailV01)),\(String(format: "%.3f", sbTailV02))) ticks=\(sbTailTicks) dur=\(String(format: "%.2f", Date().timeIntervalSince(sbTailStart)))s total=(\(Int64(sbTailSum1.rounded())),\(Int64(sbTailSum2.rounded())))"
    if sbIntCount > 0 {
        s += " intMs mean=\(String(format: "%.1f", sbIntSum / Double(sbIntCount))) min=\(String(format: "%.1f", sbIntMin)) max=\(String(format: "%.1f", sbIntMax)) within3ms=\(100 * sbIntWithin / sbIntCount)% tight30=\(100 * sbIntWithinTight / sbIntCount)% target=\(String(format: "%.1f", sbTailTickMs)) mode=\(sbTailFrameMode ? "frame" : "oversample")"
    }
    return s
}

// Called from the main tap when UC's own closing event (zero deltas,
// ScrollPhase field99=4) ends a fast swipe: start the tail immediately,
// ~17ms after the close, exactly like the native close->momentum gap (~19ms).
func sbRequestTailFromClose() {
    var startLog: String? = nil
    sbLock.lock()
    // v8.4.1: gate on effective end velocity (fpd), not the last event's
    // integer pd — the pd>=20 gate was a hard on/off cliff (see header).
    // v8.5: the gated velocity is the estimated v0 (sbEstimateV0).
    // v8.7.2: this close trigger is the ONLY tail trigger (the silence
    // fallback is removed — see the v8.7.2 header), and a gate failure
    // now retires the swipe here instead of leaving it for a fallback
    // re-judgement that no longer exists.
    let ev = sbEstimateV0()
    if sbSwipeActive && !sbSynthDone && !sbTailActive {
        if max(abs(ev.0), abs(ev.1)) >= sbMinTailVelFpd {
            sbSetupTailLocked()
            startLog = "momentum synth start trigger=close v=(\(sbLastPd1),\(sbLastPd2)) v0=(\(String(format: "%.3f", sbTailVFpd1)),\(String(format: "%.3f", sbTailVFpd2))) (\(sbTailFrameMode ? "frame-locked" : "oversample"))"
        } else {
            sbSynthDone = true
            sbSwipeActive = false
            startLog = "momentum synth skipped trigger=close endv=(\(sbLastPd1),\(sbLastPd2)) vfpd=(\(String(format: "%.3f", ev.0)),\(String(format: "%.3f", ev.1))) (<\(sbMinTailVelFpd))"
        }
    }
    sbLock.unlock()
    if let s = startLog { log(s) }
}

func sbTimerTick() {
    let off = sbRefreshKillSwitch()
    var posts: [(phase: Int64, pd1: Int64, pd2: Int64, fpd1: Double, fpd2: Double, sp: Int64, f100: Int64, sender: Int64)] = []
    var logs: [String] = []
    sbLock.lock()
    if off && sbTailActive { sbTailActive = false; sbTailGen += 1 }
    if sbTailActive {
        let nowMach = mach_absolute_time()
        if nowMach >= sbTailNextPost {
            // Absolute-deadline pacing on the tail's grid (v8.4: always
            // the 120Hz oversample step): advance by exactly one grid step
            // per post so jitter never accumulates; clamp if the thread
            // fell far behind.
            sbTailNextPost &+= sbMsToTicks(sbTailTickMs)
            if sbTailNextPost < nowMach { sbTailNextPost = nowMach &+ sbMsToTicks(sbTailTickMs) }
            if sbTailLastPostMach != 0 {
                let dt = sbTicksToMs(nowMach &- sbTailLastPostMach)
                sbIntCount += 1; sbIntSum += dt
                if sbIntCount == 1 || dt < sbIntMin { sbIntMin = dt }
                if dt > sbIntMax { sbIntMax = dt }
                if abs(dt - sbTailTickMs) <= 3.0 { sbIntWithin += 1 }
                if abs(dt - sbTailTickMs) <= 0.3 * sbTailTickMs { sbIntWithinTight += 1 }
            }
            sbTailLastPostMach = nowMach
            // v8.5 native-model tick order: judge the CURRENT velocity,
            // post with it, decay afterwards. The first tick therefore
            // carries full v0 (native mom=1 does; pre-v8.5 decayed
            // before posting, ~6% under in the first 17ms). End rules:
            // 2.5s backstop; in the creep regime (entered when
            // max|fpd| < 0.9) end at max|fpd| < 0.10 or after 0.45s
            // of creep — then the zero-delta End (phase 3).
            let elapsed = Date().timeIntervalSince(sbTailStart)
            let avNow = max(abs(sbTailVFpd1), abs(sbTailVFpd2))
            var endTail = elapsed > 2.5
            if !endTail {
                if sbTailCreeping {
                    if avNow < sbCreepFloorFpd || Date().timeIntervalSince(sbTailCreepStart) > sbCreepMaxSec {
                        endTail = true
                    }
                } else if avNow < sbCreepEnterFpd {
                    sbTailCreeping = true
                    sbTailCreepStart = Date()
                }
            }
            if endTail {
                posts.append((3, 0, 0, 0, 0, 0, 0, sbTailSender))
                logs.append(sbEndSummary())
                sbTailActive = false
            } else {
                // pointDelta via cumulative rounding over this step's travel
                // (v * 10 * step/17 per step): emit the increment of
                // round(cumulative fractional travel), carrying the remainder.
                sbTailCum1 += sbTailVFpd1 * 10.0 * (sbTailTickMs / 17.0)
                sbTailCum2 += sbTailVFpd2 * 10.0 * (sbTailTickMs / 17.0)
                let e1 = Int64(sbTailCum1.rounded()) - sbTailEmitted1
                let e2 = Int64(sbTailCum2.rounded()) - sbTailEmitted2
                sbTailEmitted1 += e1; sbTailEmitted2 += e2
                let phase: Int64 = sbTailTicks == 0 ? 1 : 2
                posts.append((phase, e1, e2, sbTailVFpd1, sbTailVFpd2, 0, 1, sbTailSender))
                sbTailTicks += 1
                sbTailSum1 += Double(e1); sbTailSum2 += Double(e2)
                if sbDebug {
                    logs.append("synthtick #\(sbTailTicks) pd=(\(e1),\(e2)) fpd=(\(String(format: "%.3f", sbTailVFpd1)),\(String(format: "%.3f", sbTailVFpd2))) creep=\(sbTailCreeping ? 1 : 0)")
                }
                // Decay for the NEXT tick: velocity-dependent ratio
                // (sbDecayRatio) in the substantive regime, the fixed
                // creep ratio once creeping — per-17ms values scaled
                // to this tick's step.
                let r = sbTailCreeping ? sbCreepRatio : sbDecayRatio(avNow)
                let stepDecay = pow(r, sbTailTickMs / 17.0)
                sbTailVFpd1 *= stepDecay; sbTailVFpd2 *= stepDecay
            }
        }
    } else if !off && sbSwipeActive && !sbSynthDone {
        if let lt = sbLastTime, Date().timeIntervalSince(lt) >= 0.050 {
            // v8.7.2: NO tail from silence anymore (the fallback is
            // removed — full-day measurement in the v8.7.2 header:
            // UC emission never ends mid-flight, so silence means
            // the fingers have already reached ~zero velocity).
            // Retire the swipe; the next real event re-arms it via
            // sbTrackSwipe. The would-have-tailed cases (estimated
            // v0 over the gate) are logged as suppressed so the
            // phantom-glide population stays countable.
            let ev = sbEstimateV0()
            sbSynthDone = true
            sbSwipeActive = false
            if max(abs(ev.0), abs(ev.1)) >= sbMinTailVelFpd {
                logs.append("momentum synth suppressed trigger=silence estv0=(\(String(format: "%.3f", ev.0)),\(String(format: "%.3f", ev.1))) lastv=(\(sbLastPd1),\(sbLastPd2)) (no close event — no tail, v8.7.2)")
            } else if sbDebug {
                logs.append("swipe retired (silence, estv below gate) estv0=(\(String(format: "%.3f", ev.0)),\(String(format: "%.3f", ev.1)))")
            }
        }
    }
    let genAtCollect = sbTailGen
    sbLock.unlock()
    for p in posts {
        // v8.3.3: if a cancel landed after this tick collected its posts,
        // drop them — a stray momentum post after the End frame would
        // restart the app's simulation and undo the stop.
        sbLock.lock(); let g = sbTailGen; sbLock.unlock()
        if g != genAtCollect { break }
        sbPostMomentum(phase: p.phase, pd1: p.pd1, pd2: p.pd2, fpd1: p.fpd1, fpd2: p.fpd2, sender: p.sender, scrollPhase: p.sp, field100: p.f100)
    }
    for l in logs { log(l) }
}

// MARK: - Input source toggle via TIS

func sourceID(_ src: TISInputSource) -> String {
    guard let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

func findSources() -> (abc: TISInputSource?, jp: TISInputSource?) {
    guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else {
        return (nil, nil)
    }
    var abc: TISInputSource? = nil
    var jp: TISInputSource? = nil
    for s in list {
        let id = sourceID(s)
        if id == "com.apple.keylayout.ABC" { abc = s }
        if id == "com.apple.inputmethod.Japanese" || id.hasSuffix(".Japanese") { jp = s }
    }
    return (abc, jp)
}

func postCtrlSpace() {
    let src = CGEventSource(stateID: .privateState)
    for down in [true, false] {
        if let e = CGEvent(keyboardEventSource: src, virtualKey: 49, keyDown: down) {
            e.flags = .maskControl
            e.setIntegerValueField(.eventSourceUserData, value: MAGIC)
            e.post(tap: CGEventTapLocation(rawValue: 0)!)
        }
    }
}

func postKanaEisu(toJapanese: Bool) {
    // Absolute mode keys (JIS kana=104 / eisu=102). Unlike the out-of-band TIS call,
    // these travel in the app's own key-event stream, in order with the typing that
    // follows, so the focused input session switches mode synchronously.
    let src = CGEventSource(stateID: .privateState)
    let kc: CGKeyCode = toJapanese ? 104 : 102
    for down in [true, false] {
        if let e = CGEvent(keyboardEventSource: src, virtualKey: kc, keyDown: down) {
            e.setIntegerValueField(.eventSourceUserData, value: MAGIC)
            e.post(tap: CGEventTapLocation(rawValue: 0)!)
        }
    }
}

@discardableResult
func toggleInputSource() -> Bool {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
        postCtrlSpace(); log("toggle: no current source, ctrl+space fallback"); return false
    }
    let curID = sourceID(cur)
    let (abc, jp) = findSources()
    // Rule: Japanese -> ABC, anything else -> Japanese (absolute target, not a blind toggle)
    let isJP = (curID != "com.apple.keylayout.ABC") && (curID.contains("Japanese") || curID.contains("Kotoeri") || curID.contains("inputmethod"))
    let toJP = !isJP
    let t = isJP ? abc : jp
    guard let targetSource = t else {
        postCtrlSpace(); log("toggle: target not found (cur=\(curID)), ctrl+space fallback"); return false
    }
    let st = TISSelectInputSource(targetSource)
    postKanaEisu(toJapanese: toJP)
    let targetID = sourceID(targetSource)
    log("toggle: \(curID) -> \(targetID) status=\(st) kanaEisu=\(toJP ? "kana" : "eisu")")
    // Re-assert: something external (UC source sync / per-context restore) sometimes
    // flips the source back within a few hundred ms, while the menu bar had already
    // shown the switch. Verify at +150ms and +450ms; if reverted and no newer toggle
    // happened, select the absolute target again (idempotent, never double-toggles).
    toggleSeq += 1
    let seq = toggleSeq
    for (delay, label) in [(0.15, "+150ms"), (0.45, "+450ms")] {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            guard seq == toggleSeq else { return }
            guard let now = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
            let nowID = sourceID(now)
            if nowID == targetID {
                log("verify \(label): ok, still \(targetID)")
            } else {
                log("verify \(label): REVERTED to \(nowID), re-asserting \(targetID)")
                let (a2, j2) = findSources()
                if let t2 = toJP ? j2 : a2 { TISSelectInputSource(t2) }
                postKanaEisu(toJapanese: toJP)
            }
        }
    }
    return st == noErr
}

func doToggle() {
    lastToggle = Date()
    toggleInputSource()
}

func postFnFlags(on: Bool) {
    let src = CGEventSource(stateID: .privateState)
    if let e = CGEvent(keyboardEventSource: src, virtualKey: 179, keyDown: on) {
        e.type = .flagsChanged
        e.flags = on ? CGEventFlags(rawValue: 0x800000) : CGEventFlags(rawValue: 0)
        e.setIntegerValueField(.eventSourceUserData, value: MAGIC)
        e.post(tap: CGEventTapLocation(rawValue: 0)!)
    }
}

func fieldDump(_ event: CGEvent) -> String {
    // Dump non-zero raw CGEvent fields. Gesture events encode subtype/phase/deltas
    // in fields that Swift's CGEventField enum only partly names, so scan raw indices.
    var parts: [String] = []
    for raw in [UInt32](0...10) + [UInt32](40...135) {
        if let f = CGEventField(rawValue: raw) {
            let v = event.getIntegerValueField(f)
            if v != 0 { parts.append("i\(raw)=\(v)") }
        }
    }
    for raw in UInt32(90)...UInt32(135) {
        if let f = CGEventField(rawValue: raw) {
            let v = event.getDoubleValueField(f)
            if v != 0.0 { parts.append("d\(raw)=\(String(format: "%.4f", v))") }
        }
    }
    return parts.joined(separator: " ")
}

func g9FieldDump(_ event: CGEvent) -> String {
    // v9-gesture-probe: scan ALL raw fields 0...130, integer and double.
    // The double scan uses a magnitude floor (1e-100): integer fields read
    // back through the double accessor come out as denormal bit patterns
    // (~1e-307) and would print as noise on every line; any real double
    // payload (phases, fractional deltas, magnification) is far above it.
    var parts: [String] = []
    for raw in UInt32(0)...UInt32(130) {
        guard let f = CGEventField(rawValue: raw) else { continue }
        let v = event.getIntegerValueField(f)
        if v != 0 { parts.append("i\(raw)=\(v)") }
    }
    for raw in UInt32(0)...UInt32(130) {
        guard let f = CGEventField(rawValue: raw) else { continue }
        let v = event.getDoubleValueField(f)
        if v != 0.0 && abs(v) >= 1e-100 { parts.append("d\(raw)=\(String(format: "%.4f", v))") }
    }
    return parts.joined(separator: " ")
}

let mask: CGEventMask =
    (1 << CGEventType.keyDown.rawValue) |
    (1 << CGEventType.keyUp.rawValue) |
    (1 << CGEventType.flagsChanged.rawValue) |
    (1 << CGEventType.scrollWheel.rawValue)

let callback: CGEventTapCallBack = { proxy, type, event, refcon in
    if event.getIntegerValueField(.eventSourceUserData) == MAGIC {
        return Unmanaged.passUnretained(event)
    }
    // NOTE (v8.2, updated v8.4.2): tail cancellation is per-case below,
    // not unconditional here. Measured (20:22-20:37 log): UC sends NO
    // trailing events after its closing event — completed tails saw
    // zero real UC events within 200ms of starting — so any real UC
    // scroll event that arrives while a tail runs IS new finger
    // contact and cancels it (nonzero: new-scroll-delta; zero-delta:
    // touch-follow, v8.4.2). Keys cancel too; modifier changes don't.
    let fnNow = event.flags.contains(.maskSecondaryFn)
    switch type {
    case .scrollWheel:
        // v5-probe logging (kept) + v8 scrollbridge processing (UC senders only).
        scrollCount += 1
        let d1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let d2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        let pd1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let pd2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let fpd1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fpd2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let isCont = event.getIntegerValueField(.scrollWheelEventIsContinuous)
        let mom = event.getIntegerValueField(CGEventField(rawValue: 123)!) // kCGScrollWheelEventMomentumPhase
        let sp99 = event.getIntegerValueField(CGEventField(rawValue: 99)!) // ScrollPhase: 1 began, 2 changed, 4 = closing event (native + UC)
        let srcUD = event.getIntegerValueField(.eventSourceUserData)
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let sender = event.getIntegerValueField(CGEventField(rawValue: 87)!) // HID sender ID (Gate A)
        // Cancel policy: v8.4 nonzero-delta takeover (Yuji 20:20) PLUS
        // v8.4.2 touch-follow (Yuji 20:37: "スクロールに触れた時にすぐ
        // 追従する"). While a tail runs, ANY real UC scroll event kills
        // it at first contact — nonzero deltas (reason=new-scroll-delta,
        // the v8.3 gesture continuum) and zero-delta contact events
        // alike (reason=touch-follow: a finger placed to stop emits
        // ONLY zero-delta events — measured 20:31-20:37: 32 tails each
        // saw exactly one mid-tail sp=8 zero-delta event and ran on
        // 53-1029ms past it). NO grace window: across the 49 completed
        // tails in the 20:22-20:37 log there were ZERO real UC events
        // within 200ms after tail start — UC's close (sp=4) is the
        // trigger itself, processed below in this same callback before
        // any tail exists, so there are no same-swipe trailing
        // artifacts; the earliest zero-delta contact arrived +318ms.
        // This is NOT the v8.3.2 stop machinery: no phase/velocity
        // interpretation of intent, no End frame, no pointer-move /
        // mouse-down / modifier cancels — the tail simply dies and the
        // finger's own events flow untouched (this tap never swallows
        // or reorders scroll events; it returns them unmodified apart
        // from the slow-drag amp rewrite below, which applies to the
        // finger's drags exactly as before).
        if pd1 != 0 || pd2 != 0 || fpd1 != 0 || fpd2 != 0 {
            sbCancelTail(reason: "new-scroll-delta")
        } else if sender > sbSenderThreshold && mom == 0 && !sbNativeSenders.contains(sender) {
            sbCancelTail(reason: "touch-follow", detail: "sp=\(sp99) sender=\(sender)")
        }
        if probeEnabled { log("scroll #\(scrollCount) cont=\(isCont) d1=\(d1) d2=\(d2) pd1=\(pd1) pd2=\(pd2) fpd1=\(String(format: "%.3f", fpd1)) fpd2=\(String(format: "%.3f", fpd2)) mom=\(mom) sp=\(sp99) srcUD=\(srcUD) pid=\(pid) sender=\(sender)") }
        // --- v8 target selection ---
        if mom != 0 && sender != 0 { sbNativeSenders.insert(sender) } // momentum => native, learned permanently
        let learnedNative = sbNativeSenders.contains(sender)
        let isUC = !learnedNative && sender > sbSenderThreshold
        if isUC && isCont == 1 && mom == 0 {
            // v8.3: capture the template for momentum synthesis (Mos method)
            // from the last real UC event, and probe whether UC events carry
            // an IOHIDEvent at all (first 5 events; also verifies the
            // ScrollX<->fpd2 / ScrollY<->fpd1 mapping against real values).
            if pd1 != 0 || pd2 != 0 { sbStoreTemplate(event, sender: sender) }
            if sbIohidProbeCount < 5 {
                sbIohidProbeCount += 1
                if let hid = sbIOHIDEvent(of: event) {
                    var extra = ""
                    if let getf = sbGetFloatFn {
                        extra = " hidX=\(String(format: "%.3f", getf(hid, sbHidScrollX))) hidY=\(String(format: "%.3f", getf(hid, sbHidScrollY))) fpd=(\(String(format: "%.3f", fpd1)),\(String(format: "%.3f", fpd2)))"
                    }
                    log("uc iohid=present sender=\(sender)\(extra)")
                    Unmanaged<AnyObject>.fromOpaque(hid).release()
                } else {
                    log("uc iohid=absent sender=\(sender)")
                }
            }
        }
        if !sbRefreshKillSwitch() && isUC && isCont == 1 && mom == 0 {
            // v8.7: smoothing stage FIRST (slow-regime cumulative
            // redistribution, sbSmoothTouch; nil = pass-through).
            // Runs before the gain stage so steps are not amplified,
            // and the gain's instantaneous-|pd| key is read from the
            // smoothed pd, which damps the taper's own gain wobble.
            var spd1 = pd1, spd2 = pd2, sfpd1 = fpd1, sfpd2 = fpd2
            let smOut = sbSmoothTouch(pd1: pd1, pd2: pd2, fpd1: fpd1, fpd2: fpd2, sp: sp99, sender: sender)
            if let o = smOut {
                spd1 = o.pd1; spd2 = o.pd2; sfpd1 = o.fpd1; sfpd2 = o.fpd2
                // v8.7.1 WRITE ORDER (critical): DeltaAxis FIRST, then
                // FixedPt, then PointDelta LAST. Writing DeltaAxis after
                // the others makes the system re-derive FixedPt :=
                // trunc(DeltaAxis) and PointDelta := 8*DeltaAxis,
                // annihilating every sub-1.0 fpd event (the v8.7.1
                // header has the standalone-test proof). Same order as
                // sbPostMomentum. d is native-shaped via sbLineDelta.
                let sd1 = sbLineDelta(sfpd1), sd2 = sbLineDelta(sfpd2)
                event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: sd1)
                event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: sd2)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: sfpd1)
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: sfpd2)
                event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: spd1)
                event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: spd2)
                sbVerifyRewrite(event, pd1: spd1, pd2: spd2, fpd1: sfpd1, fpd2: sfpd2, d1: sd1, d2: sd2)
            }
            if spd1 != 0 || spd2 != 0 || sfpd1 != 0 || sfpd2 != 0 {
                // v8.6 Track A: combined touch-phase gain = the v8.4.1
                // taper (max|pd| <= 14, UNCHANGED: x1.75 at 0 -> x1.0
                // at 14) x the v8.6 progressive gain (sbProgGain:
                // x1.00 at |pd|<=14, linear to x1.30 at |pd|>=160),
                // applied to the SMOOTHED values (v8.7). In the taper
                // zone prog is exactly 1.0. (History: v8's flat x1.75
                // zone step at |pd|=10 and the taper rationale are in
                // the v8 / v8.4.1 headers.)
                let ampMax = max(abs(spd1), abs(spd2))
                let taperMul = ampMax <= 14 ? 1.75 - 0.75 * (Double(ampMax) / 14.0) : 1.0
                let progMul = sbProgGain(ampMax)
                let ampMul = taperMul * progMul
                var epd1 = spd1, epd2 = spd2, efpd1 = sfpd1, efpd2 = sfpd2
                if ampMul > 1.001 {
                    epd1 = Int64((Double(spd1) * ampMul).rounded())
                    epd2 = Int64((Double(spd2) * ampMul).rounded())
                    efpd1 = sfpd1 * ampMul
                    efpd2 = sfpd2 * ampMul
                    // v8.7.1: same DA -> FixedPt -> PointDelta write
                    // order and native-shaped d as the smoothing stage
                    // above (DA-last re-derives and clobbers the rest).
                    let gd1 = sbLineDelta(efpd1), gd2 = sbLineDelta(efpd2)
                    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: gd1)
                    event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: gd2)
                    event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: efpd1)
                    event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: efpd2)
                    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: epd1)
                    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: epd2)
                    sbVerifyRewrite(event, pd1: epd1, pd2: epd2, fpd1: efpd1, fpd2: efpd2, d1: gd1, d2: gd2)
                    scrollAmpCount += 1
                    if probeEnabled && (scrollAmpCount <= 200 || scrollAmpCount % 100 == 0) {
                        log("scrollamp #\(scrollAmpCount) pd1 \(spd1)->\(epd1) pd2 \(spd2)->\(epd2) m=\(String(format: "%.3f", ampMul)) taper=\(String(format: "%.3f", taperMul)) prog=\(String(format: "%.3f", progMul)) key=\(ampMax) sm=\(smOut != nil ? 1 : 0)")
                    }
                }
                // v8.6 ESTIMATOR DECISION: track the POST-GAIN deltas
                // (epd/efpd — what was actually delivered to apps), not
                // the raw UC emit. The tail must continue the motion
                // the screen performed, and the v8.5 v0 estimator was
                // calibrated on native EMITTED rates = the native
                // driver's POST-gain values; our delivered stream is
                // the analog. (Pre-v8.6 tracking was pre-amp; the
                // v8.1 rule still holds — zero-delta events are never
                // tracked, they would zero the end velocity.)
                sbTrackSwipe(pd1: epd1, pd2: epd2, fpd1: efpd1, fpd2: efpd2, sender: sender)
            }
            if pd1 == 0 && pd2 == 0 && fpd1 == 0 && fpd2 == 0 && sp99 == 4 {
                // UC's own closing event (verified in the labeled UC logs:
                // zero deltas + ScrollPhase=4, same as native). The gesture
                // is already closed, so start the momentum tail on the next
                // 17ms cadence. v8.7.2: this is the ONLY tail trigger —
                // there is no silence path anymore (see v8.7.2 header).
                sbRequestTailFromClose()
            }
        }
        if probeEnabled && scrollCount <= 100 { // v8: scan window reduced from 300 to cut log spam
            // v7-probe Q1: full raw-field scan, excluding fields already logged above.
            let already: Set<UInt32> = [
                CGEventField.scrollWheelEventDeltaAxis1.rawValue,
                CGEventField.scrollWheelEventDeltaAxis2.rawValue,
                CGEventField.scrollWheelEventPointDeltaAxis1.rawValue,
                CGEventField.scrollWheelEventPointDeltaAxis2.rawValue,
                CGEventField.scrollWheelEventFixedPtDeltaAxis1.rawValue,
                CGEventField.scrollWheelEventFixedPtDeltaAxis2.rawValue,
                CGEventField.scrollWheelEventIsContinuous.rawValue,
                123, // momentumPhase, logged as mom=
                87, // HID sender ID, logged as sender=
                CGEventField.eventSourceUserData.rawValue,
                CGEventField.eventSourceUnixProcessID.rawValue,
            ]
            var parts: [String] = []
            for raw in UInt32(0)...UInt32(140) {
                if already.contains(raw) { continue }
                guard let f = CGEventField(rawValue: raw) else { continue }
                let v = event.getIntegerValueField(f)
                if v != 0 { parts.append("i\(raw)=\(v)") }
            }
            for raw in UInt32(0)...UInt32(140) {
                if already.contains(raw) { continue }
                guard let f = CGEventField(rawValue: raw) else { continue }
                let v = event.getDoubleValueField(f)
                if v != 0.0 { parts.append("d\(raw)=\(String(format: "%.4f", v))") }
            }
            if !parts.isEmpty {
                log("scrollx #\(scrollCount) extra \(parts.joined(separator: " "))")
            }
        }
        return Unmanaged.passUnretained(event)
    case .flagsChanged:
        // v8.4 (v8.3 policy): modifier changes no longer cancel a tail
        // (that cancel predates v8.3.2 but is outside Yuji's 20:20 keep-list).
        let otherMods = event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
        if fnNow && !fnWasOn && otherMods.isEmpty {
            // Fn pressed alone: toggle NOW (on press, not release), swallow the Fn.
            fnWasOn = true
            suppressGlobeUntil = Date().addingTimeInterval(1.0)
            if Date() < suppressFnUntil {
                fnToggled = false
                log("fn-on suppressed (dup of globe179 cycle)")
                return nil
            }
            fnToggled = true
            log("fn-on -> toggle (press)")
            doToggle()
            return nil
        }
        if !fnNow && fnWasOn {
            fnWasOn = false
            fnToggled = false
            suppressGlobeUntil = Date().addingTimeInterval(1.0)
            log("fn-off swallowed")
            return nil
        }
        if fnNow { fnWasOn = true }
        return Unmanaged.passUnretained(event)
    case .keyDown, .keyUp:
        sbCancelTail(reason: "key")
        let kc = event.getIntegerValueField(.keyboardEventKeycode)
        if kc == 179 {
            if type == .keyDown {
                if Date() < suppressGlobeUntil {
                    log("globe179 suppressed (dup of fn cycle)")
                } else if Date().timeIntervalSince(lastToggle) > 0.3 {
                    suppressFnUntil = Date().addingTimeInterval(0.6)
                    log("globe179 -> toggle")
                    doToggle()
                } else {
                    log("globe179 (deduped)")
                }
            }
            return nil
        }
        if fnWasOn && fnToggled && type == .keyDown {
            // Fn is being used as a modifier: undo the press-toggle, flush Fn, pass key.
            fnToggled = false
            log("fn used as modifier -> revert toggle, flush fn")
            toggleInputSource()
            postFnFlags(on: true)
        }
        return Unmanaged.passUnretained(event)
    default:
        if type.rawValue == 0xFFFFFFFE || type.rawValue == 0xFFFFFFFF {
            log("main tap disabled raw=\(type.rawValue), re-enabling")
            if let t = mainTapPort { CGEvent.tapEnable(tap: t, enable: true) }
        }
        return Unmanaged.passUnretained(event)
    }
}

// v6-probe-gesture (LOG-ONLY): listen-only catch-all tap. Never modifies, never
// swallows. Answers: does any gesture/other event arrive on the Mac via UC?
let probeCallback: CGEventTapCallBack = { proxy, type, event, refcon in
    let raw = type.rawValue
    if raw == 0xFFFFFFFE || raw == 0xFFFFFFFF {
        log("probe tap disabled raw=\(raw), re-enabling")
        if let t = probeTapPort { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == MAGIC {
        // v8.2 verification: log our own synthesized momentum/closing events as
        // the probe tap observes them, so posted field values (fractional
        // FixedPt, phases) and real inter-post intervals can be checked in the
        // log instead of trusting the creation code.
        if raw == 22 {
            let mom = event.getIntegerValueField(CGEventField(rawValue: 123)!)
            let sp = event.getIntegerValueField(CGEventField(rawValue: 99)!)
            if (mom != 0 || sp != 0) && probeDetailAllowed(22) {
                let pd1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
                let pd2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
                let fpd1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
                let fpd2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
                let d1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
                // v8.3 Chrome view: Chromium consumes the NSEvent conversion
                // (scrollingDeltaX/Y, hasPreciseScrollingDeltas, momentumPhase,
                // phase), so log exactly that view of our synthetic events.
                var nsView = ""
                if let ns = NSEvent(cgEvent: event) {
                    nsView = " nsPrecise=\(ns.hasPreciseScrollingDeltas ? 1 : 0) nsMom=\(ns.momentumPhase.rawValue) nsPhase=\(ns.phase.rawValue) nsSd=(\(String(format: "%.2f", ns.scrollingDeltaX)),\(String(format: "%.2f", ns.scrollingDeltaY)))"
                }
                // v8.3.1: prove the posted timestamp is fresh (template copies
                // would otherwise carry the swipe's stale timestamp and break
                // every consumer's time axis). Age at probe-tap delivery time.
                let nowNs = Double(mach_absolute_time()) * Double(sbTimebase.numer) / Double(sbTimebase.denom)
                let tsAgeMs = (nowNs - Double(event.timestamp)) / 1_000_000.0
                nsView += " tsAgeMs=\(String(format: "%.1f", tsAgeMs))"
                log("synthseen mom=\(mom) sp=\(sp) pd=(\(pd1),\(pd2)) fpd=(\(String(format: "%.3f", fpd1)),\(String(format: "%.3f", fpd2))) d1=\(d1)\(nsView)")
            }
        }
        return Unmanaged.passUnretained(event)
    }
    // v9-gesture-probe (LOG-ONLY superset): full-detail capture for the
    // event families that could carry a UC multi-finger signature —
    // gesture-range raw types, mouse button down/up (button number +
    // click state), and dragged events. This tap is listen-only; nothing
    // here modifies or swallows any event, and the main tap's production
    // paths are untouched. Gate B (19:27) tested 3-finger SWIPES only and
    // read a narrower field set; taps, physical clicks, 4-finger and
    // pinch/spread were never captured at this depth.
    let g9GestureTypes: Set<UInt32> = [18, 19, 20, 29, 30, 31, 32, 34]
    let g9ButtonTypes: Set<UInt32> = [1, 2, 3, 4, 25, 26]
    let g9DragTypes: Set<UInt32> = [6, 7, 27]
    if g9GestureTypes.contains(raw) || g9ButtonTypes.contains(raw) || g9DragTypes.contains(raw) {
        var g9Allow = true
        if g9DragTypes.contains(raw) {
            // Dragged events can arrive at pointer rate during normal use;
            // detail-log the first 2000 per type, then count-only.
            let c = (g9DragLogged[raw] ?? 0) + 1
            g9DragLogged[raw] = c
            g9Allow = c <= 2000
            if c > 2000 && c % 2000 == 0 { log("g9 drag raw=\(raw) count=\(c) (detail capped)") }
        }
        if g9Allow {
            g9Index += 1
            let btn = event.getIntegerValueField(.mouseEventButtonNumber)
            let click = event.getIntegerValueField(.mouseEventClickState)
            let sender = event.getIntegerValueField(CGEventField(rawValue: 87)!)
            let loc = event.location
            var nsInfo = ""
            if let ns = NSEvent(cgEvent: event) {
                // Same v6 safety rule: magnification only on .magnify,
                // rotation only on .rotate — anything else aborts.
                nsInfo = " nsType=\(ns.type.rawValue) nsSubtype=\(ns.subtype.rawValue)"
                if ns.type == .magnify { nsInfo += " mag=\(String(format: "%.4f", ns.magnification))" }
                if ns.type == .rotate { nsInfo += " rot=\(String(format: "%.2f", ns.rotation))" }
                nsInfo += " ndx=\(String(format: "%.3f", ns.deltaX)) ndy=\(String(format: "%.3f", ns.deltaY)) ndz=\(String(format: "%.3f", ns.deltaZ))"
            }
            log("g9 #\(g9Index) raw=\(raw) ts=\(event.timestamp) flags=0x\(String(event.flags.rawValue, radix: 16)) sender=\(sender) loc=(\(Int(loc.x)),\(Int(loc.y))) btn=\(btn) click=\(click)\(nsInfo) \(g9FieldDump(event))")
        }
        return Unmanaged.passUnretained(event)
    }
    if raw == 10 || raw == 11 || raw == 12 {
        // keyDown/keyUp/flagsChanged: compact g9 line so keyboard traffic
        // is also placed in the same index/timestamp space as the bursts.
        g9Index += 1
        let kc = event.getIntegerValueField(.keyboardEventKeycode)
        let sender = event.getIntegerValueField(CGEventField(rawValue: 87)!)
        log("g9 #\(g9Index) raw=\(raw) kc=\(kc) flags=0x\(String(event.flags.rawValue, radix: 16)) sender=\(sender)")
        return Unmanaged.passUnretained(event)
    }
    switch raw {
    case 5:
        // mouseMoved: count only. (v8.4: the v8.3.2 pointer-movement tail
        // cancellation is removed — v8.3 cancel policy, Yuji 20:20.)
        moveCount += 1
        if moveCount % 2000 == 0 { log("probe movecount=\(moveCount)") }
        return Unmanaged.passUnretained(event)
    case 6, 7, 27:
        // dragged: count only, log a heartbeat every 2000. (Mouse events
        // never cancel a tail under the current policy — count only.)
        moveCount += 1
        if moveCount % 2000 == 0 { log("probe movecount=\(moveCount)") }
        return Unmanaged.passUnretained(event)
    case 1, 3, 25:
        // left/right/other mouse-down: v8.4 (v8.3 policy) — mouse-down no
        // longer cancels a tail (that cancel was a v8.3.2 addition).
        return Unmanaged.passUnretained(event)
    case 10, 11, 12, 22:
        // keyDown/keyUp/flagsChanged/scrollWheel: already handled by the main tap.
        return Unmanaged.passUnretained(event)
    default:
        let c = (otherCounts[raw] ?? 0) + 1
        otherCounts[raw] = c
        if probeDetailAllowed(raw) {
            var nsInfo = ""
            if let ns = NSEvent(cgEvent: event) {
                // NOTE: magnification is only valid on .magnify events and rotation
                // only on .rotate events; calling them on other types throws an
                // NSAssertion and aborts the process (observed in v6 first deploy).
                nsInfo = " nsType=\(ns.type.rawValue) nsSubtype=\(ns.subtype.rawValue)"
                if ns.type == .magnify { nsInfo += " mag=\(String(format: "%.4f", ns.magnification))" }
                if ns.type == .rotate { nsInfo += " rot=\(String(format: "%.2f", ns.rotation))" }
                nsInfo += " ndx=\(String(format: "%.3f", ns.deltaX)) ndy=\(String(format: "%.3f", ns.deltaY)) ndz=\(String(format: "%.3f", ns.deltaZ))"
                // v7-probe Q2 VERDICT: DEAD. touches(matching:.any) was tried here;
                // reading NSTouch.normalizedPosition aborted the process with an
                // NSAssertion (crash reports 2026-12-21 19:19:00 / 19:19:08, stack:
                // -[NSTouch normalizedPosition] -> closure #3 -> processEventTapData).
                // The one event logged before the crash showed touches=0. Per the
                // one-crash rule the whole touches path is removed, not retried.
            }
            // v9-gesture-probe: any OTHER type also lands in the g9 line
            // family (full 0...130 field dump), under the rolling throttle.
            g9Index += 1
            let btn = event.getIntegerValueField(.mouseEventButtonNumber)
            let click = event.getIntegerValueField(.mouseEventClickState)
            let sender = event.getIntegerValueField(CGEventField(rawValue: 87)!)
            let loc = event.location
            log("g9 #\(g9Index) raw=\(raw) cnt=\(c) ts=\(event.timestamp) flags=0x\(String(event.flags.rawValue, radix: 16)) sender=\(sender) loc=(\(Int(loc.x)),\(Int(loc.y))) btn=\(btn) click=\(click)\(nsInfo) \(g9FieldDump(event))")
        } else if c % 500 == 0 {
            log("g9 raw=\(raw) count=\(c) (detail throttled)")
        }
        return Unmanaged.passUnretained(event)
    }
}

guard let tap = CGEvent.tapCreate(tap: CGEventTapLocation(rawValue: 0)!,
                                  place: CGEventTapPlacement(rawValue: 0)!,
                                  options: CGEventTapOptions(rawValue: 0)!,
                                  eventsOfInterest: mask,
                                  callback: callback,
                                  userInfo: nil) else {
    log("TAP CREATE FAILED (permission?)")
    exit(1)
}
mainTapPort = tap
log("capsbridge v10-prod tap created (press-trigger, TIS + kana/eisu absolute, scrollbridge v8.7.2 active, probe logging OFF)")
if probeEnabled { log("scrollbridge probe tap created") }
if let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] {
    for s in list { log("source: \(sourceID(s))") }
}
let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

// v6-probe-gesture: wide listen-only probe tap (all CGEventType bits 1..38,
// including raw 29 = gesture, which the Swift enum does not expose).
var probeMask: CGEventMask = 0
for i in 1...38 { probeMask |= (CGEventMask(1) << CGEventMask(i)) }
if probeEnabled, let ptap = CGEvent.tapCreate(tap: CGEventTapLocation(rawValue: 0)!,
                                place: CGEventTapPlacement(rawValue: 0)!,
                                options: CGEventTapOptions(rawValue: 1)!, // listenOnly
                                eventsOfInterest: probeMask,
                                callback: probeCallback,
                                userInfo: nil) {
    probeTapPort = ptap
    let psrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, ptap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), psrc, .commonModes)
    CGEvent.tapEnable(tap: ptap, enable: true)
    log("v9-gesture-probe probe tap created (listen-only, mask bits 1..38)")
} else if probeEnabled {
    log("v9-gesture-probe probe TAP CREATE FAILED")
}

// v6-probe-gesture: NSEvent global monitor as a second, independent observation
// path for gesture-family events (delivered as NSEvent, not raw CGEvent).
if probeEnabled {
    nsMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.gesture, .magnify, .swipe, .rotate, .beginGesture, .endGesture, .smartMagnify, .pressure]) { ev in
        var extra = ""
        if ev.type == .magnify { extra += " mag=\(String(format: "%.4f", ev.magnification))" }
        if ev.type == .rotate { extra += " rot=\(String(format: "%.2f", ev.rotation))" }
        log("nsmon type=\(ev.type.rawValue) subtype=\(ev.subtype.rawValue)\(extra) dx=\(String(format: "%.3f", ev.deltaX)) dy=\(String(format: "%.3f", ev.deltaY))")
    }
    log(nsMonitor != nil ? "v9-gesture-probe nsmon registered" : "v9-gesture-probe nsmon FAILED (nil)")
}

// v8.3.1 vsync anchor: create the display link for the main display, record
// its nominal period, and start it. Callbacks are sparse in this CLI
// process (trial: 21 then stall) but every one re-anchors the grid phase;
// the period itself is a stable rational (400022/24000000 s = 16.66758ms
// on this Mac's 60Hz main display).
var sbLink: CVDisplayLink? = nil
if CVDisplayLinkCreateWithActiveCGDisplays(&sbLink) == kCVReturnSuccess, let l = sbLink {
    sbDisplayLink = l
    let nom = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(l)
    if nom.timeScale > 0 {
        let secs = Double(nom.timeValue) / Double(nom.timeScale)
        sbFrameMs = secs * 1000.0
        sbVsyncLock.lock()
        sbVsyncPeriodTicks = UInt64(secs * 1_000_000_000.0 * Double(sbTimebase.denom) / Double(sbTimebase.numer))
        sbVsyncLock.unlock()
    }
    CVDisplayLinkSetOutputCallback(l, sbVsyncCallback, nil)
    CVDisplayLinkStart(l)
    log("vsync anchor: display link started, nominal frame \(String(format: "%.3f", sbFrameMs))ms")
} else {
    log("vsync anchor: display link FAILED, oversample pacing fallback")
}

// v8.3.1 scrollbridge timer: dedicated thread paced by mach_wait_until against
// absolute deadlines (2ms poll, fine enough for the 8.33ms oversampled tick).
// v8.1's GCD sleep(8ms) loop actually delivered ~35-37ms post intervals
// (measured from start/end log pairs) — nanosleep on a coalesced background
// queue overshoots badly. Deadline pacing here cannot drift.
// v8.6 Track B: poll tightened 2ms -> 1ms so deadline lateness stays
// well under the 4.167ms tick in the 240Hz experiment (and halves the
// worst-case lateness at 120Hz too).
let sbTimerThread = Thread {
    let poll = sbMsToTicks(1)
    var deadline = mach_absolute_time()
    while true {
        deadline &+= poll
        let now = mach_absolute_time()
        if deadline < now { deadline = now &+ poll }
        _ = mach_wait_until(deadline)
        sbTimerTick()
    }
}
sbTimerThread.name = "scrollbridge-timer"
sbTimerThread.qualityOfService = .userInteractive
sbTimerThread.start()
_ = sbRefreshKillSwitch()
log("scrollbridge v9-gesture-probe active (v8.7.2 config, production behavior unchanged): pacing=\(String(format: "%.0f", 1000.0 / sbTickMs))Hz (tick \(String(format: "%.2f", sbTickMs))ms) cancel=touch-follow, v8.7.2 = v8.7.1 PLUS the silence fallback REMOVED (tails start ONLY on UC's sp=4 close, logged trigger=close; >=50ms silence retires the swipe and logs 'momentum synth suppressed trigger=silence' for would-have-tailed cases; close-path gate failures retire + log skipped trigger=close; needsClose machinery deleted; see v8.7.2 header for the full-day measurement: 1,822/2,244 gestures end with sp=4, no-close endings always reach |fpd|~0, 148 phantom silence tails/day) — v8.7.1 config was: v8.7 PLUS the DeltaAxis write-order fix (DA first, native-shaped d via sbLineDelta, debug-gated sbVerifyRewrite read-backs; see v8.7.1 header) — v8.7 config was: v8.6 config PLUS the slow-regime smoothing stage (see v8.7 header: per-axis cumulative redistribution BEFORE taper/prog gain, effective-fpd + pd channels, gamma = 1 - w*(1-0.5), w = 1 - smoothstep(2,4,key fpd), bit-identical pass-through at key >= 4 fpd, residual flushed onto the closing event so per-gesture sums are exact, debug smooth lines under scrollbridge.debug, scrollamp sm= marker) with the v8.5 native-model tail UNCHANGED (span-normalized v0 over last ~50ms capped at 1.5x window peak, gate >= \(sbMinTailVelFpd) fpd, first tick full v0, velocity-dependent decay anchors 0.920@0/0.926@2/0.933@3.5/0.945@>=5 per 17ms, native creep end below 0.9 fpd ratio 0.94 floor 0.10 cap 0.45s, 2.5s backstop) + Track A touch-phase progressive gain (fit on 13 native vs 68 UC captured swipes, binned rising step-ratio L1 0.289 raw -> 0.271 fitted: scalar on max|pd|, x1.00 at |pd|<=14, linear to cap x1.30 at |pd|>=160, multiplied with the UNCHANGED v8.4.1 taper x1.75@0 -> x1.0@14 which alone governs |pd|<=14; scrollamp lines carry m/taper/prog/key) + estimator reads POST-GAIN deltas (delivered values; native calibration basis is post-gain emitted rates) + Track B pacing as logged in this line's pacing= field (240Hz candidate vs v8.5's 120Hz baseline: end-line intMs mean~9.1 within3ms~73% over 39 tails; tight30 metric added for cross-rate comparison; timer poll 1ms); v8.4.2 touch-follow cancel UNCHANGED (any real UC scroll event during a tail cancels it at first contact: nonzero reason=new-scroll-delta, zero-delta reason=touch-follow; key reason=key; no End frame on cancel, no grace), momentum synth template-copy (Mos) + IOHIDEvent sync (SR/MMF, dlsym SPI) + fractional-fpd sub-pixel accumulator, write order DA->FPD->PD, synth posts at CURRENT pointer location (v8.3.2 fix), fresh mach timestamps, close-event trigger ONLY (v8.7.2; the 50ms silence fallback described in older headers is removed), generation guard drops timer posts collected before a cancel, end logs carry v0+ticks+dur+total+intMs, kill switch ~/Applications/syskey-probe/scrollbridge.off, per-tick debug via ~/Applications/syskey-probe/scrollbridge.debug")

CFRunLoopRun()
