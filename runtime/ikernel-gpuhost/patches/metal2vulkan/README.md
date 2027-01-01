# Metal2Vulkan overlays for iKernel

The GPU builder reads the [iDroid pin](../../../../tools/oneios-tool/crates/oneios-tool/src/build_ikernel.rs)
and applies the upstream manifest, the numbered mail patches here in filename order,
then the [userland patches](../../../../userland/metal/ikernel-patches/metal2vulkan).
Each patch is a separate commit. The gaps preserve existing patch numbers.

## FD644 overwritten home zero elision and diagnostics

[0047](0047-fd644-skip-overwritten-home-zero.patch) skips allocation-time plain
`Zero::Color` / `Zero::DepthStencil` clears on Android Turnip Adreno 644 when the
exact submission draining an image's upload home move overwrites the entire
single-level, single-layer, non-volume, non-view image across all aspects in a
full-`render_area` `LoadAction::Clear` (or colour `DontCare`) render pass inside
the batch's wait-free leading segment before any prior `hold_texture`, unbound
read, `backs`, or `overs` copy touches it. It rewrites `Homing::first` directly
to the image's home layout. `ONEIOS_FD644_SKIP_OVERWRITTEN_ZERO=0` restores eager
allocation clears.

[0048](0048-fd644-diag-restarts-and-clears.patch) adds opt-in diagnostics behind
`ONEIOS_FD644_DIAG=1` (zero allocations and zero locks when unset): device
capability line (including `unified_layouts`, `raster_order_all`, and
`lazily_allocated`), per-site render-pass restart counters (with `barrier` and
`unslotted_read` shown under `other`), and top-20 cleared/skipped texture shapes
tagged with the skip/keep reason (`Skipped`, `Standalone`, `CurrentHolding`,
`NotCleared`, `Stopped`, `Blocked`, `Collided`, `OtherHoming`), printed every
30 s and on device drop.

Both patches are replay-verified across all 144 patches (92 upstream + 40
runtime + 12 userland) with `git apply --check`, `git diff --check`, and
`tests::one_path` allowlist checks. Not yet compiled or executed on Android or
lavapipe (no local NDK/CI auth in this environment).

## FD644 memoryless scratch initialization

[0043](0043-fd644-skip-memoryless-home-zero.patch) avoids clearing eligible
memoryless scratch twice on Android Turnip Adreno 644: once at allocation and
again when its render pass begins. Only standalone, render-only, single-level,
single-layer, single-sample 2D colours qualify. Initial memoryless contents are
undefined; valid first use still gets the explicit clear or the existing zero
clear for `DontCare`. All attachment-read barriers and interrupted-pass stores
remain. Ordinary textures, depth/stencil, emulated words, XR/extra planes and
more complex descriptors retain their initialization.

The default is scoped to Android `Turnip Adreno (TM) 644`. Set
`ONEIOS_FD644_SKIP_SCRATCH_ZERO=0` before opening the device to roll back.
Other GPUs, GMEM policy, Metal capabilities and thermal controls are unchanged.
The startup line `FD644 memoryless scratch: pass clears kept, allocation zeros omitted`
identifies the enabled path. The existing `rt-diag memory` counters measure
remaining allocation clears, not render-pass clears.

The patch includes pure profile/descriptor guards and a Vulkan pixel regression
for scratch clears, interruption/reload and ordinary texture initialization.
From the prepared Metal2Vulkan root on a Linux x86-64 host with Docker or
Podman and the pinned Rust toolchain, use upstream's `lavapipe-image` helper.
Its image pins Mesa 26.2.4, LLVM 23.1.1, and Vulkan loader and Khronos
validation layers 1.4.363.0. Cargo compiles on the host; its runner executes
the same 18-test selection inside the image:

```sh
scripts/lavapipe-image/lavapipe-image ensure
scripts/lavapipe-image/lavapipe-image run -- llvm-as --version
cargo +nightly-2026-11-03 generate-lockfile
export CARGO_TARGET_DIR="$PWD/target/cpuicd"
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER="$PWD/scripts/lavapipe-image/lavapipe-image run --read $CARGO_TARGET_DIR --env METAL2VULKAN_TEST_REQUIRE_PINNED_LLVM=1 --"
RUSTFLAGS="--cfg m2v_cpu_icd" \
  cargo +nightly-2026-11-03 test --locked -p metal2vulkan-runtime --lib -- \
  --test-threads=1 --nocapture texture::memoryless_transient_tests:: tests::memoryless:: \
  tests::present::on_device::every_device_renders_into_a_drawable_and_signals_its_present
```

CI runs this selection after the non-release Android GPU build and saves
`ci-native-gpu-tests/scratch-tests.log`. Tagged releases skip this test step;
run host tests before releasing. The Android library compiled in run
`52980202471`, but the regression binary did not compile: the drawable
load-mapping test still used the old `Pass::check` API.
[0044](0044-check-drawable-loads-with-a-pass-instance.patch) checks each
descriptor into a fresh pass, retaining its load-op and pixel assertions.
It is a separate test-only adaptation and replaces no upstream patch.
CI also executes that drawable test, checking retained and cleared pixels.
Run `52985917298` then compiled the Android library and ran this selection:
11 passed and 6 failed. Five shader fixtures rejected the old LLVM assembler;
one descriptor test found `BGRA10XR` still qualifying for skipped zeroing.
`Plan::extended` denotes Vulkan's extended-usage flag, not Metal XR emulation.
[0045](0045-keep-emulated-scratch-initialized.patch) separately requires
`FormatEmulation::Direct`, adds explicit single-plane XR regression coverage
and keeps every earlier descriptor case. It replaces no upstream patch.

The latest scratch CI run,
[52990059391](https://github.com/console-ramoops/OneiOS/actions/runs/52990059391),
reported 16 passed and 2 failed on CPU Vulkan (llvmpipe, Mesa 25.2.8). The
Private baseline attempted CPU readback and received
`Refused(TextureBytesPrivate)`. Separately, the interrupted MSAA resolve
still has a boundary-row pixel mismatch; that failure remains unresolved.

[0046](0046-read-private-scratch-through-shared-blit.patch) corrects only
the Private baseline's readback. It keeps the source Private and uses the
GPU blit API to copy its full image into a Shared texture. The destination
is filled with a nonzero sentinel and checked before measuring the Private
allocation. After flushing and waiting for that allocation's initialization,
the test still requires exactly one clear and `private.image_size()` cleared
bytes, excluding the Shared destination's initialization. The blit retains
both textures until its command buffer retires and completes before the
full-image zero comparison. All DontCare, Clear, interruption, store and
rollback assertions remain; the MSAA test and runtime code are unchanged.
It replaces no upstream patch.

All 142 upstream and local patches, including 0046, applied separately from
the pinned source archive with `git apply --check` before each application on
2026-12-31. After formatting, the replay's corrected source files matched the
reviewed workspace (`out/m55-gpu-work/verify-0046-series.log`). Runtime and
replay `cargo fmt --all --check` and static invariants passed. Local review
of 0046 checked forward application against
the prepared 0045 source and reverse application against the prepared replay,
where 0046 was already applied. The source diff is confined to the Private
readback, with its exact clear accounting and existing assertions retained.
These are source checks; 0046 has no compiled or executed test result, and
the corrected GPU selection still needs a passing CI run. No changed GPU
library is installed; phone not booted, with no performance improvement claimed.

## Integer imageblock writes

[0027](0027-key-integer-imageblock-slice-types.patch) lets a compute kernel use the
numeric type in its storage image choice. An integer AIR imageblock slice can omit
signedness. Even a formatless SPIR-V storage image needs a signed or unsigned
sampled type. Without a choice the translator still requests
`StorageTextureFormat`. With one it records `StorageTextureNumericType` as a
variant dependency. Other shader stages keep their existing checks.

The host regression `integer_slice_at_slot_three_takes_the_bound_numeric_type`
reproduces the missing input on a synthetic compute kernel and checks both types
across the translator's supported formatless profiles.

The full translator suite passed on Linux in serial at
[iDroid 2ec513e1](https://github.com/tiann/iDroid/commit/2ec513e1).
At [iDroid 60710777](https://github.com/tiann/iDroid/commit/60710777dd401b5d7846961d7ba6aebc6b7b0851),
both the baseline and patched builds reported 82 changed cells against
the table at semantics version 2489. The translator was at 2492. The table
requires macOS `metal-as` to regenerate and was left unchanged.

[0028](0028-specialize-compute-slice-bindings.patch) handles that request when
Reims creates a compute pipeline from a function. The runtime builds an unsigned
variant for state queries and unsigned bindings. At dispatch it checks the
texture view's numeric type and existing storage access requirements. Signed
and mixed bindings use the compute cache with a storage choice for every
affected slot. A rebind invalidates the encoder's choice. Missing bindings,
incompatible formats and precompiled functions that cannot be specialized
remain errors. No Vulkan feature is forced on.

The regression for [issue 463, item 2](https://github.com/akshaynexus/OneiOS/issues/463)
uses an authored integer slice at texture slot 3. With Khronos validation enabled,
the same pipeline wrote `-2` to `R32Sint` and `65534` to `R32Uint` on an
RTX 2070 SUPER and RX 6900 XT. Rebinding the signed view reused the cached
variant. Run from the prepared Metal2Vulkan root with LLVM and the Vulkan
validation layer available.

```sh
cargo test --lib -p metal2vulkan integer_slice_at_slot_three
cargo test --lib -p metal2vulkan-runtime integer_slice_types
RUSTFLAGS="--cfg m2v_gpu" cargo test --lib -p metal2vulkan-runtime tests::imageblock:: -- --test-threads=1
```

Phone not booted. After staging the rebuilt iKernel GPU runtime, exercise camera
capture and check for successful output and no pipeline or dispatch refusals for
`H13FastPostDemosaicProc::postDemosaicProcStage_dotFix` in the Reims log.

## Driver selection

[0029](0029-table-mali-subpass-ordering.patch) moves the existing proprietary
Mali subpass ordering check into the driver table. It preserves all driver
versions and the rasterization-order capability gate. The driver table tests
cover the selection. The source check `tests::one_path` now passes without
an exception. Host-tested only. On iDroid 1a7bdada, 0000-1 uses the
`InputAttachmentReads` driver row for the Qualcomm workarounds.

## Maps rendering, XR10 alpha, and buffer-backed framebuffer fetch

The [December 21 manifest](https://github.com/tiann/iDroid/blob/409148180bd899feae6a7394d98bbe96addc552f/gpu/patches/metal2vulkan/series)
replaces five overlays. Entries 88 and 89 handle scaled vertex formats for
Maps routes and multisample tile reads on PowerVR DXT build 6967606 (0030 and
0031), including the scaled attribute test previously in 0036.
Entry 90 pairs with Reims entry 56 for XR10 alpha across IOSurface
views and feedback reads (0032 and Reims 0026). The translator already passed
the old 0034 cache epoch. Local 0018 uses semantics 2533 and artifact
format 649 for its render constant tables. See the [patch mapping](../metal2vulkan-base/README.md).

[0033](0033-preserve-buffer-target-inputs.patch) and
[0035](0035-keep-fetch-on-linear-retry.patch) keep input-attachment capability
on buffer-backed render targets through linear layout retries.

For [#468](https://github.com/akshaynexus/OneiOS/issues/468), the three-target
indexed test exposed a layout mismatch on Vulkan drivers that support both
ordered input attachments and feedback. [Userland 0003](../../../../userland/metal/ikernel-patches/metal2vulkan/0003-OneiOS-dynamic-feedback-loop-pre-move-layout-and-cro.patch)
chooses feedback layouts before the render pass captures them.
Manifest entry 73 keeps the in-pass dependency flags and read mask consistent
with the drawing subpass, including sampled reads of array textures.
[0037](0037-match-pixel-barriers-to-the-subpass.patch) retains the repeated
indexed draw test. [0038](0038-fetch-two-plane-colours-by-owner.patch)
uses the original RGB8 two-plane texture's descriptor to read its float backing.
The existing 4:4:4 and 4:2:0 test previously stopped at `FetchedAttachment`.

[0039](0039-copy-live-targets-for-bound-buffer-reads.patch) pairs with
userland 0004. An explicit vertex, index or shader buffer read overlapping
a copied colour target can now see its live bytes. The GPU copies from
the attachment's actual layout between renderings. Unbound accesses still
cannot overwrite the attachment. The regression checks the visible clear,
the final store and a disjoint buffer in the same allocation.

[0040](0040-check-attachment-ordering-and-feedback-counts.patch) updates only
the renderer tests. A clear followed by a read of the same pixel requires
an in-pass barrier when the pass starts in the feedback layout or uses an
input attachment. A later layout move still costs one interruption. A read
of another pixel after a barrier requires global ordering even if an earlier
read already ordered its own pixel. The tests check exact counts for inputs,
feedback and shadow copies, including the XR10 alpha descriptor for render-only
feedback. They retain the pixel comparisons.

Userland [0006](../../../../userland/metal/ikernel-patches/metal2vulkan/0006-keep-general-layout-until-a-feedback-read.patch)
keeps `GENERAL` through clears for aliasable and unified images, deferring any layout
change until the read. The pinned translator now checks both XR10 planes on the
feedback and input attachment paths, taking over userland 0007.
[0008](../../../../userland/metal/ikernel-patches/metal2vulkan/0008-reset-recorded-submissions-on-device-reuse.patch)
keeps the recorder from counting another device's submissions on Vulkan handle reuse.

Run from the prepared Metal2Vulkan root with LLVM and the Khronos validation
layer. Select the intended driver with `VK_DRIVER_FILES` if necessary. The
CPU Vulkan run uses Mesa lavapipe with ordered inputs and feedback.

```sh
RUSTFLAGS="--cfg m2v_cpu_icd" cargo test -p metal2vulkan-runtime --lib -- --test-threads=1 \
  tests::fetch:: tests::render_pass:: tests::texture_barrier:: tests::one_path:: tests::in_place_reads:: tests::pass_counts::
RUSTFLAGS="--cfg m2v_gpu" cargo test -p metal2vulkan-runtime --lib -- --test-threads=1 \
  tests::fetch:: tests::render_pass:: tests::texture_barrier:: tests::one_path:: tests::in_place_reads:: tests::pass_counts::
```

Both host runs passed 57 tests. The ordered-instance case requires raster
order, which lavapipe exercised and both desktop GPUs lacked. The 30
`in_place_reads`, `pass_counts` and `render_pass` tests also passed with
lavapipe's feedback and unified-layout extensions hidden in separate runs
using the upstream `no_feedback_loop_icd` and `no_unified_layouts_icd` examples.

Host-tested only. The device log does not identify the app that submitted
the refused draw. See [GPU validation on the phone](../../../../docs/gpu.md#ikernel-maps-rendering-464-and-468).

## Ordered input barriers on the Galaxy S23 Ultra

For [#469](https://github.com/akshaynexus/OneiOS/issues/469),
the pinned translator tracks which colours an
ordinary draw can write using the pipeline's Vulkan write masks. When the
subpass orders input reads, a draw to the foreground can leave repeated
reads of an unchanged backdrop alone. Writes to the foreground stay pending
until a barrier covers them. The first read after a load or restart still
pays its barrier. Unordered reads, cross-pixel sampling and shadow copies keep
their previous ordering. Upstream covers 0041 through `unflagged` and `reads_any`.
Userland 0003 applies after it without depending on the old boolean mask.

Run the test on a Vulkan implementation with rasterization-order colour
attachment access and the Khronos validation layer, for example lavapipe.
Use the prepared Metal2Vulkan tree and LLVM's `llvm-as`.

```sh
RUSTFLAGS="--cfg m2v_cpu_icd" cargo test -p metal2vulkan-runtime --lib -- \
  --test-threads=1 --nocapture tests::in_place_reads:: tests::pass_counts:: tests::render_pass:: tests::visibility::
```

The two-colour regression recorded nine ordered reads with two barriers,
down from eight. Every texel of both targets matched.
[0042](0042-test-visibility-on-ordered-input-and-feedback-paths.patch) checks
visibility queries on both paths. Ordered input had one query split and one
barrier. Sampled feedback has three splits and four barriers when the
initial layout is feedback. If the first draw changes the layout, the
transition replaces one barrier. Both paths must return 192 and 64 samples.

Before the December 21 iDroid update, all 40 tests above passed with feedback disabled and with unified layouts
disabled in separate runs. A broader selection of 142 tests passed on
lavapipe and desktop GPUs. The desktop GPUs exercised fallback paths.
Host-tested only, with no S23 Ultra boot.

After the update, the [combined tree](../../../../docs/port-handoff/gpu-patches.md#verification)
passed 91 Vulkan tests on lavapipe and 91 in the desktop GPU run. The build
tool also checks the order and contents of all eight userland patches that
follow this series.

## Pinned source compatibility

The runtime overlays apply in filename order after the pinned iDroid series.
The queue scheduler, device test labels, two-plane fetch ownership and
visibility tests retain their separate patches. Their context is aligned
with Metal2Vulkan 2d78d33a. The complete runtime series was applied to the
pinned source in an isolated checkout on macOS. This verifies patch application;
Android compilation and phone behavior require the matching GPU build and boot.
