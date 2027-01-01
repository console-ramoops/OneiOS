# M55 and Scion performance research

Research date: 2026-12-31. The M55 owner reports about 60 FPS on non-blurred
surfaces and about 30 FPS on blur-heavy surfaces, and chose 720p after the 540p
trial gave no perceived improvement. This comparison does not establish a
hardware limit or a single cause for those differences.

## What Scion changed

The relevant comparison is the native-Mali S9-family port on iOS 27 24B156,
not its older software-compositing path. Mali kernel changes cannot be applied
directly to the M55's Android-hosted iKernel, Reims and Adreno Turnip stack.

| Change | Scion evidence | M55 relevance |
|---|---|---|
| SpringBoard animation requests raised to 60 | [PR 635](https://github.com/Scion-Project/scion-kernel/pull/635), [source at 71570a30](https://github.com/Scion-Project/scion-kernel/blob/71570a30ffb5e78c89dce1c4e5a04572c909ca55/tools/ios27/metal/sbfps.m), merged December 12 | A specific native-Mali swipe A/B measured 43.8 to 58.7 motion FPS. The implementation covers display links, CAAnimation, SBFFluidBehaviorSettings and SBFAnimationSettings. This is a deliberate rate-policy change, not proof that the same gain transfers. |
| Reuse same-size closed GPU allocations | [PR 1121](https://github.com/Scion-Project/scion-kernel/pull/1121), merged December 25 | Addresses allocation/cache-attribute churn on Mali. No resulting frame-time improvement was measured in that PR. OneiOS already pools allocations; pool misses on actual compositor intermediates would need evidence before another pool is justified. |
| Wait for the client's submitted GPU work | PR 1121 and [Scion's performance notes](https://github.com/Scion-Project/scion-kernel/blob/d5adeeeb2de455c5ff6865c9e2a9b60485ed4dcd/docs/ios27/PERFORMANCE.md) | Avoids global GPU-idle waits. OneiOS already has client-specific completion notifications and command-buffer/sequence-specific waits in the reviewed paths. |

The 58.7 FPS figure is one measured gesture in Scion's documented A/B, not a
claim about every screen or a directly comparable benchmark of this M55.

## What the M55 actually ran

The installed `reims-graphics.bundle/reims-graphics` contains OneiOS's
[display-link hook](../userland/metal/DisplayLinks.inc). Reading the existing
iOS unified logs confirms that the hook ran; finding its strings in the bundle
alone would not have established that. No new phone boot was needed.

| UTC | Process | Evidence |
|---|---|---|
| 09:51:20.377835 | powerd | `com.apple.system.lowpowermode = 1` in the flicker-free 720p run |
| 09:51:36.192887 | SpringBoard | `OneiOS display links: hooked (made 2 fps 1 range 1)` |
| 09:51:49.169173 | SpringBoard | `in-process animation link at the panel's rate (asked 48..120, 0)` |
| 09:51:51.571447 | SpringBoard | `kept: SBUIPreciseClockTimer asks 15..120, 15` |
| 11:02:23.324179 | powerd | `com.apple.system.lowpowermode = 1` in the 540p trial |
| 11:02:38.624257 | SpringBoard | `OneiOS display links: hooked (made 2 fps 1 range 1)` |
| 11:02:56.661734 | SpringBoard | `in-process animation link at the panel's rate (asked 48..120, 0)` |

SpringBoard's saved state dumps also retain a Low Power Mode assertion during
both runs. This is an established policy state, not proof that it caused a
30 FPS ceiling, all CPU load, or the blur cost. Do not silently override the
owner's power preference or the independent battery-temperature return guard.

The current OneiOS hook covers CADisplayLink factories and its two setters. It
does not hook CAAnimation's preferred-frame-rate setter or the two SpringBoard
settings getters used by Scion. That is a confirmed coverage difference; the
saved logs do not establish the effective values of those unhooked methods.

Scion raises qualifying low display-link requests regardless of the target.
Copying that policy unchanged would also raise the M55's observed 15 FPS
SBUIPreciseClockTimer. OneiOS intentionally preserves these idle timers after
an earlier idle-redraw/heat regression. Any adaptation must distinguish actual
animations from clocks and other idle work, validate Objective-C method types
before replacing implementations, and leave other-device defaults alone.

## GPU work already handled

The reviewed OneiOS [WaitCompletions](../runtime/ikernel-gpuhost/src/host.rs)
path checks its client's wake generation; it does not drain every GPU queue.
The surface fallback snapshots that surface's writer queue/sequence targets.
The [Metal bridge](../userland/metal/rt/bridge/src/abi/command.rs) waits for the
selected command buffer's completion. These rule out simply copying Scion's
global-idle fix as a missing mechanism, but do not rule out queue contention,
driver CPU cost or other synchronization overhead.

The M55's flicker-free configuration still forces all render passes into
system memory. [Patch 0017](../runtime/ikernel-gpuhost/patches/mesa/0017-turnip-fd644-linear-sysmem.patch)
explains why this also gives otherwise memoryless attachments RAM backing.
Its selective-GMEM trial was faster in unmatched run statistics but glitched
icons. This makes the GMEM correctness fault and blur-intermediate bandwidth
concrete research targets; it does not justify re-enabling the broken path or
removing required barriers. The installed driver already includes the A6xx
separable-blur compiler changes in patch 0016.

## Outcome and remaining work

The owner subsequently compared Low Power Mode on and off and reported no
difference. Do not pursue it as the performance fix. The follow-up
[scratch-initialization optimization](m55.md#pending-scratch-clear-optimization-2026-12-31)
keeps 720p, blur and the icon-stable all-sysmem path; its build, pixel tests and
UI performance validation are pending.

Do not lower resolution again or attribute the lag to the chip alone. The
useful next fix candidates are the missing SpringBoard animation-policy
interfaces and the GMEM correctness problem that requires the expensive
all-sysmem fallback. The display-link manager hook and per-client wait
mechanism are already present. No source change is justified solely by a
matching symptom or Scion's FPS number.

Before attributing a change to blur or frame-rate policy, the next authorized
720p comparison needs an explicit, recorded Low Power Mode setting, matched
thermal conditions and the same gestures. A phone attempt should test an
actual fix, not only add tracing or toggle unexplained settings. Preserve the
idle-timer policy, thermal limits, battery return guard and tested icon-stable
launcher. No performance fix, build, setting change or phone boot was made in
this research pass.

Private evidence is retained under
`out/session-logs/m55-540-20261231/`: `720-display-policy.txt`,
`springboard-display-links.txt`, `low-power.txt` and both takeover logs.
The installed `oneios-tool ioslog show` decoded the existing native
`root/private/var` with process, time and message filters, exiting 0 for each
read. No Data image was copied and no guest process was started.
