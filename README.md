# X3Fuse Native

A native iPhone and iPad photo editor for Sigma RAW, supported camera RAW, and
ordinary photographs. SwiftUI and PhotoKit provide the library, MetalKit displays
the image, and the shared X3Fuse Rust renderer develops the pixels. No web view.
Minimum deployment target: iOS and iPadOS 17. Builds target ARM64 devices and
Apple Silicon simulators.

## Build

On an Apple Silicon Mac, install Xcode, Rust through rustup, and XcodeGen.
Open Xcode once and complete its first-launch setup. From this repository:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
bash scripts/build-engine.sh
xcodegen generate
open X3FuseNative.xcodeproj
```

Select the X3FuseNative target, enable automatic signing, choose your development
team, select your connected iPhone or iPad, and run. Enable Developer Mode and
trust the Mac if iOS asks. If your team cannot register this bundle identifier,
change the app target's identifier to one your team owns. Use Release for performance checks.
The app has bundle ID `com.sagwa.X3Fuse.native`; it can coexist with X3Fuse.
Node, Vite, and Tauri are not required. Rebuild the framework after engine changes.

## From camera to edit

- Swipe through the animated introduction. **Allow Photo Access** opens the system
  prompt and takes you to Photos if you grant access. **Use Files Only**, denial,
  and restricted access do not prevent editing files.
- In **Photos**, browse all photos, favorites, or an album. Tap to import and
  edit, or select several originals. Limited access shows only the permitted
  assets and offers **Manage**. An iCloud original may need to download.
  RAW+JPEG pairs prefer the original RAW, not a JPEG rendition.
- In **Library → +**, choose **Import from Files** for one or more photos, or
  **Import Folder** for a camera's DCIM folder. Use the native Files browser's
  Locations list for a mounted SD card, USB drive, or file provider. You can eject
  the drive **after the copy finishes**. Import creates an independent, persistent
  copy per file, including when two cards use the same filename. It does not
  write a sidecar to the original or modify anything in Photos. You can also
  drop original files from Files onto the library grid. If a provider offers
  only a rendition or a link, use the Files picker instead.
- Browse thumbnails, search filenames, sort, and filter by type. Long-press a tile
  to pick, reject, or rate it. A thumbnail shows **R** for a RAW original and
  **E** for saved edits. Both can appear together. Opening, rating or flagging
  a photo does not count as editing. In Photos, **E** can also indicate an edit
  made in Photos itself (on iOS 17, Photos also counts camera adjustments).
  For older X3Fuse recipes without recorded source defaults, the grid shows
  only edits it can establish without opening the original.
  Use Select for a batch, or More → Export All. To free device storage,
  long-press an import and confirm **Remove Imported Copy**. This removes its
  local original, recipe and marks, not the camera-card file, Photos asset, or
  exports. Unrecognized files or unsupported edits block removal.
- Tap a tile for the darkroom. On iPhone the controls sit below the canvas; with
  more width they move beside it. Pinch to zoom, drag to pan, double-tap to fit.
  When you pause a zoom or pan, the visible part sharpens from the edited source.
  Zooming does not change the crop or saved recipe. Undo/Redo groups a slider
  drag into one edit. Tap the chart to show the RGB histogram, then use the
  adjacent picker for a luma waveform, RGB parade or
  vectorscope. Scopes analyze the rendered preview.
  **Compare with Original** aligns both sides to your framing. **Image info**
  shows available capture tags such as shutter speed, ISO, lens and focal length.

Supported inputs are X3F, X3I, supported DNG and Apple-supported camera RAW
(including supported ARW and RW2 bodies), JPEG, HEIC/HEIF, PNG and TIFF. X3I
defaults to its middle exposure. Explicit SFD merging is restricted to measured
layouts **and** sufficient available process memory; see [SFD limits](docs/SFD.md).

Tap **Crop** in the toolbar for the full-screen workspace. Drag a corner, move
the selection, choose an aspect ratio, or use **Precise** for numerical control.
Rotate, straighten and correct perspective in the same draft. **Done** applies
the whole composition as one undoable edit; **Cancel** leaves it unchanged.
A supported DNG with a camera user crop opens with that framing. **Full frame**
reveals the rest of the decoded image; **Reset** restores the camera crop.

In **Film**, browse color or black-and-white stocks. Tapping a stock applies its
defaults immediately and renders it on the photo. Print or film scan, paper,
grain and halation stay in a draft until you tap **Apply**. New photos start
with film off. Turning film off and on while the same photo stays open restores
its previous film settings.

On a Sigma original, open **X3F** or **X3I** for that file's camera color modes,
X3 Fill Light, neutral white-balance sampler and full-spectrum controls. Choosing
a camera profile turns off film while preserving unrelated edits. These Sigma
controls are not offered on DNG or ordinary photos.

For RAW white balance, open **Color**. Choose **As Shot**, **Daylight**, **Cloudy**,
**Shade**, **Tungsten**, or **Flash**, or adjust **Temperature** and **Tint** directly.
On DNG and supported camera RAW files, Apple applies the chosen balance during
RAW decoding for both the preview and rendered exports. The original is unchanged.

Tone curves, HSL, Color grading and Advanced film open in the edit column,
beside the photo on wide screens and below it on iPhone in portrait. Adjust a
control to preview the unsaved result directly on the canvas. **Apply** saves
the draft as one undoable edit; **Cancel** restores the previous image. The
neutral white-balance sampler uses the same layout: tap a midtone on the fitted
photo, or position the crosshair with the sliders, then tap **Apply**.

The curve editor supports master, red, green, and blue channels. Add, move or
remove points with touch or the point controls.

Use HSL to change hue, saturation, and luminance for eight color bands. Color grading
has separate shadows, midtones, and highlights wheels, plus blending and balance.
Drag a wheel or use its hue, strength, and luminance controls. Reset band or Reset wheel changes only
the selected band or wheel. Reset HSL clears all bands. Reset grading also restores
blending to 50 and balance to 0. Monochrome sources and monochrome film hide these
color effects; the app shows a notice and keeps the values in the recipe.

Use Advanced film after enabling Film. The panel controls film exposure, paper,
automatic or manual paper exposure, direct negative scan, film and paper gamma,
filtration, couplers, grain, and halation. Apply saves the draft; Cancel discards it.
Paper exposure uses the renderer value: positive values darken the print. Gamma is
a multiplier, and filtration uses the stored values. These units differ from the
desktop contrast and brightness sliders. Direct negative scan hides print controls.
Monochrome film hides filtration and couplers, matching the desktop UI; stored
couplers still affect monochrome rendering.

Native grain controls include RMS granularity, channel offsets, blur, and sharpening.
Halation controls include scatter and halation amounts/scales, highlight boost,
boost range, and protection. Imported legacy effect settings remain active until
Use native controls is selected. This replaces that effect block with native defaults
and retains the legacy fields. Reset advanced film controls uses the catalog defaults
while keeping the film stock, calibration fields, and random seed. It does not use
stock-specific effect presets. A grain base cannot move when its channel offsets
already span the full range; the individual offsets remain editable.

Detail and noise reduction includes intensity, NLM/BM3D, luminance/chroma switches,
strength, and sharpening. Noise sliders apply on release because changes prepare
the RAW again. Accessibility adjustments apply without a drag. Advanced noise
window settings from imported recipes are kept. The app keeps the full
canonical recipe, including settings that have no native control yet. App-local
edits are saved atomically in a versioned `native-edits.json` file. Version-1
native settings migrate once against the source defaults. Unsupported, unreadable,
or externally changed edit files are preserved.

For X3F/X3I, import a desktop `.x3fuse.json` sidecar for the selected photo and confirm replacement
of the current edits. Its source hash must match. Export a sidecar to a unique folder
under Documents/Exports with the exact original filename plus `.x3fuse.json`.
Use Share or Files to copy it beside the matching desktop RAW. Imported files remain
unchanged. A sidecar requiring an unsupported merge or decoder is not applied.

**Export and recipes** offers quick sRGB output or a configurable export sheet.
Rendered JPEG and 16-bit TIFF bake the edits; set the output profile (sRGB,
Adobe RGB, ProPhoto RGB), JPEG quality or TIFF compression, and optionally fit
within pixel bounds after crop/rotation, without upscaling. Original DNG, original
16-bit TIFF and embedded JPEG extraction are separate **Sigma-only** conversions;
they do not bake your editor settings. X3I original conversions use the middle
exposure, including if the edited view is merged. A mixed selection with any
non-Sigma input offers only rendered formats. A camera without an embedded JPEG
cannot export one. Original DNG and TIFF have independent sensor denoise and
lossless compression options. Original TIFF supports sRGB, Adobe RGB, ProPhoto,
or untagged camera space; eligible profiled TIFFs offer Cineon log or a Sigma
camera mode. Unsupported modes produce a warning. DNG uses bundled lens
corrections where supported; full desktop ExifTool metadata transfer is not included.

Exports have unique names in **Files → On My iPhone/iPad → X3Fuse → Exports**.
Use Share, Save to Files, or Save to Photos (a new asset, never a replacement).
For large rendered exports, X3Fuse can trade temporary disk space for RAM
without changing the image size or quality. Keep the app in the foreground to
make progress. A paused job can be resumed after freeing space or relaunching;
cancelling it keeps finished files and never publishes a partial. On a recipe
conflict, the app offers retry or recovery into a separate copy instead of
overwriting the stored recipe.

The viewport receives RGBA pixels from the shared GPU renderer and displays them
through MetalKit. It still reads pixels back from the GPU and uploads the display
texture. Direct GPU presentation remains a measured follow-up, not a current claim.

## Engine and checks

`Engine/` owns the C ABI, cancellation, sessions, and export publication.
`Vendor/x3f-render` is the pinned renderer with local iOS export changes; see
[provenance](Vendor/README.md). Replace this snapshot with a shared versioned
package when the required renderer revision is published. `x3f-core` is pinned to
0.4.0. No local checkout outside this repository is required.

```sh
cargo test --manifest-path Engine/Cargo.toml --locked --release
cargo fmt --manifest-path Engine/Cargo.toml -- --check
```

Run the X3FuseNative scheme tests on an iOS simulator. CI builds both Rust
slices and runs the simulator tests. CI does not establish
physical-device rendering or performance.

To run the real Photos-permission and Files-picker import, edit, export and
relaunch checks on a disposable iPhone simulator, run
`bash scripts/test-media-workflow.sh` after generating the project. To also
exercise the actual Files folder picker with a nested DCIM and a real Sigma
original, run `X3F_MEDIA_RAW_FIXTURE=/path/to/photo.X3F bash scripts/test-media-workflow.sh`.
The separate `X3FuseNativeUISmoke` scheme also checks first run, inline editing panels
and real RAW fixtures, saving screenshots in the test result. First import a copied RAW into
the simulator app, or run its `--benchmark` path once. The camera matching tests
require both `DP2M0643.X3F` and `DP0Q0010.X3F`. Then run:

```sh
xcodebuild -project X3FuseNative.xcodeproj -scheme X3FuseNativeUISmoke \
  -configuration Release -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  CODE_SIGNING_ALLOWED=NO test
```

This fixture-dependent smoke check is separate from the unit suite and CI.

## Device benchmark

Place a copied X3F or X3I fixture in the app's Documents/Benchmarks folder. Launch
with `--benchmark` and optionally a fixture basename. Without a basename, the
first supported filename in sorted order is used. Results are written to
Documents/Benchmarks/report.json. The runner imports a copy, prepares a RAW,
renders a preview, and exports JPEG, TIFF, and DNG. It also checks a sidecar round
trip and renders one film preview. The report records each export time and the
exact film recipe. It then renders a combined crop, rotation, curve, and denoise
change and records its recipe, dimensions, time, and memory. The combined edit time
includes normalization and RAW preparation. An HSL and grading preview runs after
the first preview, before exports and the denoise change, and records its exact
recipe and wall time. For this color check only, a monochrome source uses Standard
with monochrome disabled. An advanced film, grain, and halation preview also runs
before exports with source-default denoise and the same color-source adjustment.
Its exact canonical recipe, dimensions, wall time, and memory sample are recorded.
This does not change the saved photo edits. The report records background and
memory-warning cancellations. It samples physical footprint every 50 ms.
These samples are a lower bound on peak memory.

See [performance checks](docs/PERFORMANCE.md) for the fixture matrix and baseline.
Processing timings do not measure tap latency or display frame rate.

## Native and desktop differences

The native app ports the import, browse/cull, edit, sidecar, convert, and batch
export workflows. It is not a pixel-for-pixel replacement for every feature of
the Tauri desktop application. In particular:

- Apple RAW inputs use system white balance and demosaicing, not desktop
  LibRaw algorithms, Sigma-specific controls, or desktop RAW sidecars. Supported cameras and DNG geometries vary. Apple RAW recipes are tied
  to a validated decoder/OS identity; when an old recipe cannot be reopened,
  **Edit a New Copy** retains the original asset and saved recipe.
- Apple RAW and ImageIO sources up to **100,000,000 stored pixels** can export
  full-resolution JPEG or 16-bit TIFF from the original. Eligible RGB TIFFs
  and linear DNGs decode in bands when RAM is tight; other RAWs can still
  need a full native decode. See [low-memory export limits](docs/LOW_MEMORY_EXPORTS.md).
  For a reduced preview, **Preview JPEG** is a separate, smaller export (up
  to 1536 pixels on its long edge), never an automatic substitute for full
  resolution. See [DNG details](docs/APPLE_RAW.md).
- Calibrated camera profiles, full-spectrum mixing, a neutral white-balance
  sampler and Foveon sensor noise controls are available for compatible Sigma
  sources. They are not substituted with approximate filters on regular photos.
- Mobile uses the shared converter without the desktop ExifTool process, Finder
  Quick Look, desktop localization or desktop window management. One native
  editing window supports rotation, iPad window resizing and Files drag and drop.
  Native exports use new files rather than overwriting user-selected destinations.
- At fit, the canvas uses a small preview. When zoomed, it renders the visible
  region at display density, up to native detail or the resolution that fits
  in memory. It keeps showing the base preview if more detail isn't available.
  For hardware checks see [device handoff](docs/DEVICE_CHECK.md).

The DNG smoke suite accepts a supported full-export-size fixture (default
`accepted-linear-o1.dng`, or set the UI test runner's `X3F_DNG_UI_FIXTURE` to
the imported fixture's basename), the cropped Quattro `DP0Q0010.X3F.dng` for
the Full frame/Reset check, and the large Leica `L1003185.DNG`. The Sigma
suites use `DP2M0643.X3F` and `DP0Q0010.X3F`. These are not bundled.

The source is GPL-3.0-only. Preserve the renderer attribution and bundled notices.
