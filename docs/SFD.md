# X3I Super Fine Detail on iOS

The editor still opens an X3I on its **middle exposure** (median shutter, not the middle directory index). Existing native recipes omit `x3iSource` and keep the same identity, pixels and render version. **Looks → Super Fine Detail → Merge exposures** explicitly sets `x3iSource: "merge"`. The shared `x3f-core 0.4.0` scene preparer then merges the exposures; previews and rendered JPEG/TIFF use that scene. The middle setting serializes away again. An explicitly imported or previously saved merged recipe is not silently rendered as middle.

This does **not** change original conversions: original DNG/TIFF use the middle exposure, not edited or merged pixels. It does not extract temporary X3Fs or modify the source. `SceneLinearOptions.highlight_recovery` applies to the middle exposure; the merge keeps extended highlights. The core default does not apply post-merge sensor denoise.

## Memory admission

Only the measured seven-frame Quattro layouts below are admitted. `Engine/src/sfd.rs` inspects fixed-size headers and directories, without reading image payloads. It checks every bounded embedded frame's dimensions, raw section format/size, padded TRUE planes, JPEG and CAMF layout/sizes. Matching the filename, outer dimensions or first frame alone is not enough. The ordinary core decoder is still responsible for validating the complete payload. Other layouts remain middle-only until measured. A process launched with `X3F_X3I_*` research overrides is also not admitted.

For validated padded top-layer pixels **P**, frame count **F**, largest encoded frame **L**, the minimum *currently available to this process* is:

```
P × (192 + 4 × F) + 2 × L + 512 MiB
```

- `x3f-core/src/x3i_merge.rs` uses two passes, one frame at a time with 128-row bands, not seven simultaneous RGB decodes. Its dense accumulation phase alone can hold 88 bytes/pixel: sum 12, weights 8, ghost estimate 12, reference bins 1, current raw/BMT/gain 27, fallback/variance 28. The statistics phase instead holds reference and current samples, luma and ratios. `192P` budgets above the larger phase for producer and reference-reader decode buffers, band/warp scratch, scene RGB, allocator and renderer storage. `4PF` additionally budgets retained per-frame fits and calibration (core's 8×8 calibration block carries 40 bytes before capacity/fit scratch).
- `2L` budgets encoded data for the held reader and another working frame. A fixed **512 MiB** is left for app/framework growth. The estimate uses the actual padded width/height, not the smaller JPEG, crop or preview. Thresholds below were approximately twice the measured host peak footprint. These are conservative admission estimates for these camera layouts and the app's shipped core settings, not a system memory reservation.
- Swift shows the per-file threshold and checks `os_proc_available_memory()` on selection. The engine frees its previous prepared scene, serializes merge admission across sessions, revalidates the source layout and queries the OS **again before any merge decode**. It never substitutes total device RAM. A zero/unknown budget fails closed, including non-iOS production code. Core stage boundaries also check the remaining headroom and stop if it drops below the reserve. There is no override to force an under-budget device to merge.
- Merging and rendering run on the engine worker. The same atomic cancel token is polled by the core during decode/processing. Source changes invalidate the scene key; a failed/cancelled prepare installs no partial scene. App request revisions reject stale frames. Switching to Middle, selecting another asset, backgrounding or a memory warning can cancel the current preparation. A fresh middle render can then repopulate the cache. OS headroom is a snapshot: even a successful admission cannot guarantee against future system-wide pressure or termination.

## Real-camera evidence

Apple M1 Max (64 GiB), macOS, Metal. One process per `/usr/bin/time -l` case; debug harness with the project's optimized core/render dependencies. Each measurement includes full scene preparation and a 1024×683 GPU preview with identical `EditRecipe::default()` settings except source. These are host measurements, **not iPhone timings or jetsam tests**. The preview hashes demonstrate distinct pixels, not a quality score.

| Camera file / active → padded top | Source | Real seconds | Max RSS bytes | Peak footprint bytes | RGBA SHA-256 prefix |
| --- | --- | ---: | ---: | ---: | --- |
| `DP0Q0002.X3I`, 5424×3616 → 6272×3672 | middle | 5.13 | 1,429,749,760 | 1,743,357,536 | `3ca2edffe7335cde` |
| same | merged | 59.16 | 2,255,257,600 | 2,554,562,984 | `b3a2aaabd3e63339` |
| `_DQH1460.X3I`, 6192×4128 → 6656×4480 | middle | 6.04 | 1,831,501,824 | 2,273,609,624 | `8ce7bc26e021671a` |
| same | merged | 86.95 | 3,289,595,904 | 3,713,535,096 | `a775637299aa853b` |

Admission thresholds reported by native `Session::info`: **5,713,091,200 bytes (5.32 GiB)** and **7,253,946,152 bytes (6.76 GiB)** respectively. Many phones cannot spare this much beyond their existing app footprint. A 256px native preview before and after refused merge was byte-identical on both fixtures. The DP0Q cancellation run set the token at the second Decode event, returned `Cancelled` without a result, and took 11.25 s total (including work **before** cancellation); peak RSS 965,558,272 bytes. The DP0Q native refusal preserved a real merged sidecar byte-for-byte; attempting to replace a sidecar containing an unknown future exposure mode also left it byte-for-byte unchanged. The unit tests corrupt only the last frame's padded top-plane size and exercise zero, just-below and exactly-equal budgets.

To reproduce in this worktree (keep corpus files outside Git):

```sh
cd Engine
cargo test --locked --offline --lib sfd
cargo test --locked --offline --test sfd --no-run
# Use the executable printed by Cargo; set TEST to that exact path.
export X3F_SFD_FIXTURE=/path/to/DP0Q0002.X3I
for CASE in middle merged cancel_merge native_budget_rejection_and_middle_retry; do
  /usr/bin/time -l "$TEST" --ignored --exact "$CASE" --nocapture || exit 1
done
```

The `middle`/`merged` measurement harness calls the shared preparer explicitly on a multi-GB host. It does not introduce a production budget bypass. The refusal case exercises the actual native session, not just the shared preparer. Simulator success is not a substitute for testing under app memory pressure on a physical device.
