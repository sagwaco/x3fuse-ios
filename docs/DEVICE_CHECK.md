# Running the native studio on a device

Build the engine, generate the project, and select a development team as described
in [the README](../README.md#build). Use the **X3FuseNative** scheme, not the UI
test runner. No private fixture files, Node, or sibling checkout are needed to
build the app. If developing on the Rust side, rebuild the XCFramework before
running again; XcodeGen must be rerun after adding Swift files. Signing is local:
connect each device, select it as the run destination, and let Xcode register it
with your development team if needed. A profile that lists an iPhone does not
automatically cover an iPad.

## What the automated checks cover

- A Release ARM64 device build and local Apple Development code-signature check,
  not an installation or a device performance test.
- A disposable iPhone simulator used the real Photos authorization dialog and
  Files picker. It imported, edited and exported a photo, then reopened the saved
  edit. The folder test selected a nested DCIM with a 52 MB Merrill X3F. The
  external fixture, simulated card source and persistent imported RAW had the
  same SHA-256 after editing and relaunch. Reproduce this with
  `X3F_MEDIA_RAW_FIXTURE=/path/to/camera.X3F bash scripts/test-media-workflow.sh`.
- The iPad fixture suite exercises Merrill and Quattro RAWs and two Apple DNG
  sizes. The iPhone intro suite also checks page content after rotation with
  large text and a real denied Photos request.
- Rust fixture tests compare decoded pixels, output profiles and bit depth,
  conversion options, source-checked sidecars, cancellation and no-replace
  publication. For real-corpus runs, set `X3F_FIXTURE`, `X3F_SIDECAR_FIXTURE`
  (the matching sidecar beside that RAW), `X3F_MONO_FIXTURE`,
  `X3F_ORIGINAL_FIXTURE`, `X3F_ORIGINAL_OPTIONS_FIXTURE` (color Merrill), and
  `X3I_ORIGINAL_FIXTURE`. The separate host-only SFD measurements require
  `X3F_SFD_FIXTURE` and `cargo test --manifest-path Engine/Cargo.toml --release --test sfd -- --ignored --test-threads=1`.

## Physical acceptance

Use a few copies you can compare with the originals. Do not delete Photos assets,
reset privacy permissions, or format a card for this check.

1. First run: page through the intro. Allow selected or full Photos access.
   Verify the browser shows only what you allowed. On a Files-only installation,
   open the Photos tab later to request access explicitly.
2. From Photos, edit an ordinary JPEG/HEIC and, if available, an iCloud-only RAW.
   Check the imported filename/type. Reopen after relaunch and confirm exposure,
   crop and color edits survived. Check the library badges: an untouched RAW
   shows R, an edited JPEG shows E, and an edited RAW shows both. Reset to the
   original settings and confirm E clears. Save a rendered JPEG to Photos; it
   should add a new item, not replace the capture.
3. Connect a readable SD card or drive supported by the system Files app. Use
   **Import from Files** and **Import Folder**; select a RAW and a small DCIM
   folder. Eject **after import completes** and verify the local copies still open.
   Try a second import using expendable copies: cancel or disconnect the provider
   during a large copy. Completed imports must remain readable; the interrupted
   source must not appear as a completed asset. Duplicate filenames on separate
   cards remain separate assets. On iPad, also try dragging a file from Files.
   If the provider only supplies a rendition, use the picker for the original.
4. Rotate the device and, on iPad, resize the window. Check the canvas, tool
   categories, capture details, scopes, compare divider and export actions remain
   reachable. In Crop, combine a corner drag with rotation and perspective. Try
   Cancel, then repeat with Done and undo the composition in one step. In Film,
   swipe to a different stock and compare the rendered result. On a Sigma RAW,
   switch back to an X3F/X3I camera color mode and confirm film turns off.
   Open a DNG with a non-full DefaultUserCrop: check its initial framing, **Full
   frame**, and **Reset**. In **Color**, compare As Shot with Tungsten, set a
   custom temperature and tint, and compare the reopened edit and rendered
   JPEG/TIFF with the preview. Repeat the color check on a native camera RAW.
   On a large file, check slider and Compare latency: changing Apple RAW white
   balance requires another decode, not just a change to the displayed pixels.
5. Pick/rate two files and filter the library. Export selected images. Inspect
   dimensions, orientation, color profile, and (for TIFF) bit depth. Original
   conversions of Sigma captures are not the same as rendered edits. Files
   should appear under **On My iPhone/iPad → X3Fuse → Exports**. Using only an
   expendable test import, confirm **Remove Imported Copy** leaves files on the
   source volume, the Photos original and already exported files untouched.
6. Pinch into fine detail on a large RAW, pause, then pan to the opposite
   corner. Compare the sharpened detail against the same area of an export,
   including after crop, rotation and white balance changes. Double-tap to fit.
   Export a >24 MP original at full size as JPEG and 16-bit TIFF. Check output
   dimensions against the *edited* frame. On 4 GB hardware, run the
   [100 MP acceptance protocol](../scripts/test-bounded-export.md) using an
   isolated QA bundle and a copy of the supported LinearRaw fixture. Require
   completion of **both** formats at no more than 1 GiB starting process
   headroom. Separately check an unverified decoder safely pauses with no
   partial or lost edits; this does not count as a full-export success.
   Only try an X3I merge if the app reports enough
   headroom. Foregrounding, memory pressure and low storage depend on your device.

Physical signing, USB power/format support, device-specific Apple RAW support,
iCloud authentication, available RAM and thermal behavior are separate from a
successful Release build for `generic/platform=iOS`. No app was installed on a
personal device as part of this port's automated verification.
