# capsbridge

macOS utility (single-file Swift, no dependencies) running as a LaunchAgent (`com.yuji.capsbridge`, binary `syskey-probe`).

Two functions in one event-tap process:

- **capsbridge** — Caps Lock key remapping for JP/US input source switching (with post-switch re-assert), plus Fn handling.
- **scrollbridge** — Makes an iPad Magic Keyboard trackpad connected via Universal Control behave like a directly-connected Magic Trackpad. UC delivers no momentum phase at all, so scrollbridge synthesizes the native momentum tail on the Mac side:
  - Tail start velocity estimated from a time-normalized rate over the last ~50 ms of the touch phase (native driver model, measured)
  - Velocity-dependent decay (measured native ratios, smooth interpolation) with a native-style creep end regime
  - Tail starts only on gesture close (finger liftoff); any real UC scroll event during a tail hands control back to the finger instantly (touch-follow)
  - Low-speed smoothing stage that fills UC's FixedPt-delta dropouts (cumulative redistribution, per-gesture sum preserving), followed by a tapered low-speed gain and a mild progressive gain
  - Synthetic events are template copies of the last real UC event (preserves the attached IOHIDEvent, which is synced per tick), posted at 240 Hz
  - Kill switch: create `~/Applications/syskey-probe/scrollbridge.off` to disable all scroll processing

`native-model-audit.md` documents the measured native (direct-connection) behavior vs. the synthetic model and the remaining known gaps.

Build: `swiftc -O -framework Carbon -framework AppKit main.swift`, sign with a stable self-signed identity so the Accessibility permission survives rebuilds (`codesign -s capsbridge-dev --identifier syskey-probe` — the identifier flag is required).
