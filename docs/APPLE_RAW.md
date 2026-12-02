# Apple RAW DNG import

CIRAWFilter runs on a serial worker and passes linear RGB to the shared Rust
renderer. Fit-to-screen editing normally decodes up to 3072 pixels on the long
edge and renders a base preview up to 1536. Zooming can request more source
detail without changing the logical dimensions used for crop and film effects.
The original DNG is copied into a unique asset directory and is never changed.

## Supported subset

- Classic TIFF DNG version 1.0 through 1.7, with one full-resolution CFA or LinearRaw IFD.
- At most 100,000,000 stored and logical source pixels for editing and full-resolution export, subject to available process memory. The in-memory renderer checks its GPU page layout before full decode. Disk-backed rendering needs only the source window for the current tile.
- A valid ActiveArea, or the stored rectangle when ActiveArea is absent. Integer DefaultCrop origin and size must fit inside that area. Missing DefaultCrop is accepted only with zero active origin. The validated default crop defines the original editing frame.
- A valid RAW IFD DefaultUserCrop is the initial **editable** crop. Its normalized top, left, bottom and right refer to the decoded DefaultCrop before EXIF orientation. An absent or full-frame tag leaves the image uncropped. Full frame removes the user crop; Reset restores it. Malformed rectangles, non-unit DefaultScale and ambiguous geometry are still rejected.
- White balance defaults to As Shot. Presets and custom temperature (2000 to 50000 K) and tint (-150 to +150) use CIRAWFilter for both DNG and native camera RAW. Presets set absolute Kelvin and zero tint; As Shot restores the decoder's own neutral, including its tint. Camera gains, explicit demosaic modes, Sigma profiles, sensor monochrome, RAW denoise and fill light remain unsupported on Apple RAW. Ordinary ImageIO photos do not have RAW white balance.
- JPEG and 16-bit TIFF use native-resolution source pixels, even when resizing the export. Eligible inputs can be prepared in bands. If the exact decoder still needs more memory, the job pauses without substituting a proxy. For any reduced editing source the editor also offers a separate sRGB preview JPEG (at most 1536 pixels on its long edge). DNG conversion export and desktop sidecar exchange remain unavailable for DNG inputs.

Geometry is read from the actual RAW IFD with a bounded TIFF parser. For
DefaultUserCrop it accepts both unsigned rational coordinates and the four
32-bit floats found in some Sigma DNGs. ImageIO can report thumbnail geometry
while decoding a different RAW crop. The parser checks field types, counts,
offsets, duplicate tags, graph cycles, and conflicting RAW images.
Apple native dimensions at scale one must match the proven default crop. Scaled
output must match the planned dimensions within integer rounding. A supported DNG
decoder is selected explicitly if Apple initially chooses a camera-native decoder;
an existing supported DNG decoder is retained.

Decode forces orientation up, applies file BaselineExposure once, and retains
original EXIF orientation for the Rust renderer. RGBA32f uses extended linear sRGB;
finite negative values and values above one are retained. Reduced output can have
non-unit coverage alpha from resampling: finite positive alpha is unpremultiplied,
then set to one, with finite RGB checked again. If the decoder rounded a reduced
extent up past the last covered pixel, only a fully transparent black padding
row or column at that edge can be removed. Missing interior data is rejected.
Full-size output still requires opaque alpha. The borrowed C buffer is
validated and copied into owned RGB. Cancellation and source hashes are checked
around the blocking Apple decode and bridge. An in-progress Apple decode cannot
be interrupted inside the framework call.

Native DNG documents use inner schema 3 with an Apple bridge, OS build, and decoder
identity, inside the existing native schema 2 envelope. A changed identity rejects
old edits without overwriting them. An OS update may therefore require a future
explicit migration before old DNG edits can reopen. Sigma document behavior remains
separate. Newly accepted implicit-active-area or cropped files add
`:default-crop-v1` to the identity. A non-full user crop adds `:user-crop-v1`.
White balance is a recipe setting, not a decoder identity: changing it requests
fresh RAW pixels. The Rust renderer does not apply white balance to those pixels
a second time. Preview dimensions are not stored in recipes.
No desktop LibRaw color or white-balance parity is claimed.

Zoom uses normalized coordinates in the *edited* output, after orientation, crop
and rotation. Pans and pinches move the base immediately; after the gesture
settles, Rust renders the visible rectangle (at most a 4096-pixel requested
edge, plus pixel snapping). Apple decoding increases only as needed, up to the
native dimensions and the current memory budget. The canvas keeps at most one
sharper tile while panning over the same edit. Changing edits or returning to
fit discards it; zoom never writes to the recipe or changes the histogram.

Full export releases the preview before decoding and verifies source hash,
decoder identity and original dimensions. The full session is released on
success or failure. The in-memory path reserves 128 MiB plus 16 bytes per stored
pixel and 48 per output pixel. For an uncropped 100 MP file that requires about
6.1 GiB of **available process memory**, not installed RAM. Render and encode
also check remaining headroom. Core Image's internal allocations vary by
camera and device; 100 MP is a supported size, not a memory guarantee.
When this path does not fit, X3Fuse can decode supported RGB TIFF and LinearRaw
layouts in bands, write scene-linear floats to disk and render only the source
window each tile needs. Opaque camera decoders, including Bayer DNG, retain
the full native decode guard. See [bounded export coverage](LOW_MEMORY_EXPORTS.md)
for exact layouts, resume semantics and the outstanding physical-device gate.

To exercise exact 100 MP JPEG and TIFF exports in the simulator, set
`TEST_RUNNER_X3FUSE_TEST_100MP=1` when running `ImageSourceTests`. The test
checks native pixels against a rotated detail pattern, not just file dimensions.
The large DNG UI smoke can also use an imported RAW by setting
`X3F_LARGE_DNG_UI_FIXTURE` to its filename in the UI test runner.

## Checking crop and white balance

`ImageSourceTests` generates a small cropped LinearRaw DNG and compares the
edited preview, JPEG and TIFF with an independent Core Image render. To also
exercise a native camera file, run with `TEST_RUNNER_X3FUSE_WB_CAMERA_RAW` set
to its path. An optional `TEST_RUNNER_X3FUSE_WB_DNG` accepts the Adobe SDK's
200×200 `05_PGTM2_unsigned8.dng` **copy** with DefaultUserCrop set to
`[0.125, 0.25, 0.875, 0.75]`. Neither fixture is bundled.

The Quattro `DP0Q0010.X3F.dng` has a 5424×3616 editing frame and a non-full
floating-point user crop. Its camera framing can be applied without discarding
the surrounding pixels. This does not make every Quattro DNG decodable: in a
file with a nonzero ActiveArea origin and no explicit DefaultCrop, Apple may
return a smaller frame. The app rejects that case rather than guessing where
to place a crop.

## Stage 7 physical validation (before preview editing)

The iPad mini 6 on iPadOS 26.5.2, build 23F84, used decoder 8.dng.
The final production-helper matrix had 63 cases: 29 accepted and 34 expected
rejections. It covered Bayer and LinearRaw, all eight orientations, exposure -1/0/+1
and missing exposure, non-full crops, and conflicting thumbnail/RAW metadata.
Both malicious crop fixtures were rejected; both full-RAW controls were accepted.
The parser also passed 22 independent malformed-metadata and precedence checks.

The real Merrill DNG decoded at 4704×3136 and completed preview rendering, JPEG,
16-bit TIFF, native identity round-trip, mismatched identity rejection, unsupported
white-balance rejection, and cancellation checks. The source hash was unchanged.
Peak sampled footprint was 862,946,680 bytes for the full bridge/export harness.
That build rejected the tested Quattro DNG's non-full DefaultUserCrop. This
historical result predates editable user-crop and manual white-balance support.

Captured evidence: [helper matrix](benchmarks/stage7-apple-helper.jsonl),
[full bridge/export report](benchmarks/stage7-apple-engine.json). These are measured
fixture results, not general camera coverage or memory guarantees.

Pending edits can remain in memory if the matching session was released and the app
is inactive when validation runs. Memory warnings still cancel processing; no
resource-pressure fix is claimed. iOS 17 through 25 were not physically tested.

## Historical stage 6 macOS investigation

The following report records the earlier research before production integration.
Its recommendation to defer was superseded by the physical checks above. Its timing
figures are macOS evidence, not iOS performance results.

Reference: [Apple CIRAWFilter documentation](https://developer.apple.com/documentation/coreimage/cirawfilter).

The temporary probe sources and captured results were stored in
`/private/tmp/x3fuse-apple-raw-probe`. They are not repository dependencies.

```text
Apple RAW bridge probe, macOS only
Host: macOS 27.0.1, build 26A434, arm64. Swift 6.4. Decoder selected by Apple: 8.dng for these synthetic and Sigma files (supported list also includes 9.dng). No production or Git changes. All created artifacts are in this directory.

Reproduce:
python3 build_fixtures.py
xcrun swiftc -O -module-cache-path modules probe.swift -o probe-final
./probe-final <files> > results.jsonl
./probe-final --restore-baseline <EV files> > baseline-restored.jsonl
./probe-final --keep-orientation <orientation files> > oriented.jsonl
python3 check_probe.py
RAW services may require execution outside the agent sandbox. The assertion check passes against captured results.

Decode settings:
CIContext working color space extendedLinearSRGB, working format RGBAf; render destination extendedLinearSRGB RGBAf. exposure=0, baselineExposure=0, shadowBias=0, boostAmount=0, boostShadowAmount=0, localToneMapAmount=0, gamut mapping false. Draft false, scale 1 except explicitly labeled real-small results. Supported detail, sharpness, contrast, chroma/luma noise reduction, moire, despeckle and lens correction disabled. As-shot WB left as read. Orientation forced up except oriented.jsonl. No EDR display look enabled. Bitmap starts as NaN to detect missing writes.

Synthetic builder:
Little-endian IFD writer ported from desktop x3f-dng/tests.rs, uncompressed 16-bit Bayer and three-channel LinearRaw; 960x800; black64 white4095; camera XYZ-to-linear-sRGB matrix and neutral[.5,1,.8]; flat scene .25. Four quadrants have scene values [.1,.2,.4,.7] in stored top-left, top-right, bottom-left, bottom-right. 96x80 versions gave a nonnil filter but zero nativeSize/empty output extent; 960x800 works. No minimum supported size inferred.

Exposure:
Bayer clear-baseline means for tag -1,0,+1: .2500210951 each.
Linear clear-baseline means for tag -1,0,+1: .2500169675 each.
Restoring baselineExposure to the captured file-tag value gives Bayer means .1250105525,.2500210951,.5000422100; linear .1250084912,.2500169675,.5000339647. Ratios .5,1,2 pass 1e-6 relative tolerance.
Missing BaselineExposure tag: ImageIO DNG properties omit it, Apple baselineExposure defaults0, means match EV0. Read the file tag explicitly with default0, rather than assuming every Apple's inferred default equals a file tag. These probes confirm one-time restore semantics on tested files only.

Crop and orientation:
Stored image960x800; ActiveArea[top,left,bottom,right]=[80,120,720,840], so active720x640. DefaultCropOrigin[x,y]=[80,60], size480x400. Apple nativeSize and output are480x400: default crop is already baked. Pixel means and quadrant boundaries agree with this crop.
DefaultUserCrop[top,left,bottom,right]=[.1,.125,.9,.875] yields exactly the same sampled 4x4 RGBA grid, corner pixels, and full-image mean as the no-user-crop case for BOTH Bayer and LinearRaw. Apple ignores this user framing in this configuration. Metadata presence independently confirmed by ExifTool.
Forcing orientation up yields identical 480x400 pixels for original EXIF1..8. Keeping original orientation gives the expected 8 corner permutations and dimensions400x480 for tags5..8. Bitmap first row is the stored top row; no extra vertical flip needed with this context.render(toBitmap:) path.
Explicit full-active DefaultCropOrigin[0,0]/Size[720,640] yields720x640.
Nonzero ActiveArea with no explicit DefaultCrop yielded unexpected600x560, not720x640, for both layouts. Treat this case as unsupported until understood. Do not infer crop geometry from nativeSize or PixelWidth alone: raw.properties PixelWidth/Height report cropped dimensions.

Floating-point evidence:
Full-resolution Sigma outputs are finite with opaque alpha and retain negatives and values above1.
Merrill4704x3136: min-.03762180 max4.48933649 mean.0409926163.
Quattro5424x3616: min-.20414022 max1.38154817 mean.0360416754.
Adobe 02_jxl_linear_raw_float.dng decodes at scale1/8 with finite output, as do integer LinearRaw01 and Bayer03. 04..13 decode. Names07/08 refer to float gain maps; their main images are integer, so they are not evidence of main-image float16/32 decode. Adobe14_hdr_sdr_profiles gives nil output.
Our uncompressed32-bit float HDR fixture passes ExifTool validation but Apple gives nil output. This is a rejected fixture, not proof that all float32 DNGs are unsupported. Do not claim general float layout coverage.

Real Sigma crop metadata:
Merrill: raw SubIFD4704x3136; ActiveArea[0,0,3136,4704]; no DefaultCropOrigin/Size tags; DefaultUserCrop[0,0,1,1]; Orientation1; BaselineExposure1.9996; profile name Monochrome.
Quattro: raw SubIFD5424x3616; ActiveArea[0,0,3616,5424]; no DefaultCropOrigin/Size; DefaultUserCrop[.178097,0,.821903,1]; Orientation1; BaselineExposure0; profile name Teal and Orange.
Both ActiveArea and DefaultUserCrop appear in CIRAWFilter.properties DNG dictionary, including actual arrays, not only ExifTool output. These fields are available in the iOS ImageIO headers, but availability does not establish per-file reliability on physical iOS.

Full-resolution timing and memory, separate process per Sigma file, warm filesystem/cache, optimized Swift:
Merrill preparation+render416.50ms, bitmap render206.47ms, process wall0.73s; max RSS757284864 bytes (722.20MiB); peak footprint710444328 bytes.
Quattro preparation+render431.12ms, bitmap render235.30ms, process wall0.57s; max RSS973832192 bytes (928.72MiB); peak footprint918128056 bytes.
The probe includes a full RGBA32f buffer, Core Image allocations, and streaming stats, but no Rust RGB copy or renderer texture. These are not mobile memory budgets or cold-start benchmarks. Times exclude statistics after render. No claim of pixel parity with desktop LibRaw/color processing.

Recommendation:
Keep production deferred pending physical iOS26 evidence and crop contract decision. A possible future smallest subset is as-shot-WB-only, full-active-area decode: require finite validated ActiveArea; explicit DefaultCropOrigin[0,0]/Size equal active extent, or separately validated absent-crop/origin-zero case; full or absent user crop; unit DefaultScale; finite integral output extent exactly equal expected active dimensions after forcing up; reject anything ambiguous. Require source-specific checking of decoder version, metadata, data count, finite opaque pixels, source identity and memory budget. Reject unsupported WB/gains/picker and ALL explicit demosaic modes, not just hide UI.
Metadata can express the needed equality on iOS, but the macOS probe cannot guarantee the iOS decoder honors it. Merrill meets the observed origin-zero/no-user-crop candidate; this Quattro does not meet the no-user-crop subset. Supporting user crop later requires correct normalized recipe mapping while keeping the desktop active-area coordinate system. Supporting already-baked nonfull default crops requires a larger coordinate/export contract; do not silently apply desktop crop twice.
```

Stage 8 preview, spatial, export lifecycle, and memory measurements are recorded
in [the performance report](PERFORMANCE.md#stage-8-preview-based-dng-editing), with
raw reports and the exact helper source hashes used for physical validation.
