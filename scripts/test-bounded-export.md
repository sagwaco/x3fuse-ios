# Bounded export acceptance

## Same-backend parity and interruption (simulator)

Use the integrated **Release** engine and a freshly generated Xcode project including `Tests/BoundedExportIntegrationTests.swift`. Build `X3FuseNative` for testing on arm64 iOS Simulator first. Run from the repo root:

```sh
mkdir -p build/BoundedQA/accept
python3 scripts/test-bounded-export.py panorama build/BoundedQA/accept/Panorama20000x5000.tif
python3 scripts/test-bounded-export.py sim /absolute/path/to/X3FuseNative_iphonesimulator*.xctestrun \
  --leica '/path/to/L1003185.DNG' --chart /path/to/ColorChart100MP.dng \
  --panorama build/BoundedQA/accept/Panorama20000x5000.tif
```

The script creates and deletes **only its own simulator**, does not use Photos, and copies inputs into its isolated app's `Documents/BoundedQA`. Default runtime: iOS 18.6; override with `--runtime`. Allow several GiB of free disk and a high-memory host for full-reference renders. Unit tests also run without the external corpus; omitted tests are **skips**, not passes. Review `build/BoundedQA/accept/sim-*/Acceptance.xcresult`. Do not publish fixtures.

| Input | What is checked |
| --- | --- |
| Generated odd, asymmetric P3 TIFF, EXIF 6 | Verify negative and above-white source samples, compare every native RGB16 sample and every decoded JPEG channel, full size and edited. Check profile, depth, compression, normalized orientation, original and saved-recipe SHA-256. |
| Small rotated crop with perspective, grain and halation (Fill Light is Sigma-specific) | All five resize filters with lossless ZIP TIFF. A separate wide-halo case checks the exact native TIFF under a 32 MiB render budget. |
| Prepared band followed by zero available bytes or explicit cancel | Neither interrupt publishes a file. A fresh worker under recovered headroom must continue past the committed band and match the original JPEG. This is a worker restart, not a process-kill test. See also `ExportJobTests` for manifest recovery/publication. |
| Leica M10-R CFA DNG, 5200×7864, SHA-256 `03e4ccf7c303c3f3fb8ad9f89b47a0868bc3b1772a33d316bca30a9795151c3b` | Forced bounded vs valid high-memory reference with manual WB. A known invalid full decoder result is identified as missing parity evidence, not accepted. Separately, at 1 GiB the unproven CFA decode must pause safely, not publish or silently use another decoder. |
| ColorChart100MP linear DNG, 12500×8000, SHA-256 `af56458d3cc578907fb409fe5d894b16d446b283ca658432f9034ad615df6ef7` | Default recipe, 1 GiB capped worker, **automatic** bounded routing, both formats vs high-memory reference. |
| Generated 20000×5000 P3 panorama, orientation 6 | 100 MP including >16k dimension, asymmetric native-pixel detail, 1 GiB cap and automatic routing. Generator creates a new file exclusively; won't overwrite an existing one. |

Tests never increase the production budget. A forced route is used only to exercise the same bounded implementation on small inputs. The oracle rejects a second bounded render masquerading as a high-memory reference. Same-backend JPEGs must have identical file SHA-256. The independent decoded comparison allows a maximum absolute difference **2/255 in any RGB channel** for external device captures at the same quality. TIFF is exact, with no seams, edge exclusions, or 8-bit/color-space conversion. CI or launch failures, decoder refusals, shader errors and parity failures are not memory benchmarks.

The decoder-only 100 MP panorama peak check measures the **lifetime** process footprint. Run it alone in a fresh process, not after any high-memory reference test:

```sh
TEST_RUNNER_X3FUSE_TEST_ISOLATED_PEAK=1 xcodebuild test-without-building \
  -xctestrun "$SIM_XCTESTRUN" -destination "id=$SIM_UDID" -parallel-testing-enabled NO \
  -only-testing:X3FuseNativeTests/TIFFExportBandsTests/test100MPPanoramaUnderOneGiB
```

### Optional real storage-pause test (never fills the shared volume)

On a Mac supporting `hdiutil`, `python3 scripts/test-bounded-export.py sim "$SIM_XCTESTRUN" --small-disk` creates a **new** 96 MiB HFS+ disk image under the run folder. Only this opt-in mode mounts an image. After syncing the last source band, its test reserves space **inside that image only**, leaving 3 MiB free. The Rust render/encode disk preflight must return a typed, resumable storage pause, publish nothing, then reuse the completed source spool and produce one exact RGB16 output after freeing the reservation. This is an observed real low-capacity preflight, not an injected kernel write error. Unit tests without the marker skip this case. The runner detaches only its own mount; its sparse image and result remain in the ignored acceptance folder.

### UI process-termination evidence

On an isolated iOS simulator with the pinned `ColorChart100MP.dng` imported, use the **UI smoke** Release `.xctestrun`. Set the UI runner's `EnvironmentVariables.X3F_LARGE_DNG_UI_FIXTURE` to the imported name and `EnvironmentVariables.X3FUSE_QA_APP_CONTAINER` to the isolated app's data container (`simctl get_app_container <UDID> com.sagwa.X3Fuse.native data` after installing). Select `-only-testing:X3FuseNativeUITests/ExportRecoverySmokeTests -parallel-testing-enabled NO`. Start with no existing jobs or exports. The test caps the launched app at 1024 MiB, never raises real headroom, and terminates and relaunches it three times. It requires a committed nonfinal source checkpoint, a committed nonfinal developed checkpoint and a private ZIP encoder payload cut off strictly before the final file length. At each stop no file may be publicly listed. Only one final TIFF with the original job item ID may be shareable.

Export `BoundedRecoveryEvidence` from the `.xcresult` (`xcrun xcresulttool export attachments --path … --output-path …`). Refresh `APP_CONTAINER` with `xcrun simctl get_app_container "$SIM_UDID" com.sagwa.X3Fuse.native data` after the last launch; the simulator can rename the container between launches. On the host run `python3 scripts/test-bounded-export.py verify-recovery "$APP_CONTAINER" "$EVIDENCE_JSON" "$ORIGINAL_CHART"`. For a pre-edited seed, pass `--before-recipe` with the SHA-256 recorded before launch; the default expects a fresh seed without `native-edits.json`. This read-only check uses host libtiff to decompress every ZIP strip and reverse the horizontal predictor, compares all 600,000,000 decoded RGB16 bytes by SHA-256 to the developed checkpoint observed before the final restart, verifies TIFF tags, the sole public output, job cleanup and both DNG hashes. No application code is used for verification.

## Physical 4 GB gate (operator only, not run by the script)

Use a **consented, dedicated** 4 GB-class device and a **separate app ID**. Never install over the regular X3Fuse app, access the user's library, or run on Sang's devices without explicit authorization. Use only the synthetic ColorChart raw. Have at least 6 GiB of free device storage for source, private copy, spools and products. Keep enough result storage for repeated captures. Log hardware model, OS build, app commit, decoder/render version, Metal device and initial free disk.

1. Copy the current source to a disposable directory (not a Git worktree), including the integrated `Engine/build/X3FuseEngine.xcframework`. Change the three bundle IDs in **the copy's** `project.yml` to `com.<team>.x3fuse.boundedqa`, `com.<team>.x3fuse.boundedqa.tests` and `com.<team>.x3fuse.boundedqa.uitests`; no shared app group. Run `xcodegen generate` there. Sign with an authorized test team. Build `X3FuseNative` for testing in **Release**, device SDK, `ENABLE_TESTABILITY=YES`; no memory entitlement, Guard Malloc, sanitizer, forced budget or debugger. Confirm the built app identifier ends in `.boundedqa`. Tests enforce both that suffix and a separate opt-in before allocating any ballast.
2. Install **only that QA app** on the test device, then copy the pinned synthetic DNG to its `Documents/BoundedQA/ColorChart100MP.dng` (Xcode Devices container tools or `xcrun devicectl device copy to --device "$TEST_DEVICE" --domain-type appDataContainer --domain-identifier "$QA_ID" --source "$FIXTURE_FOLDER" --destination Documents/BoundedQA`). Do not use `--remove-existing-content`. `$FIXTURE_FOLDER` contains only the hash-verified fixture. No real imported asset, Settings preference or Photos permission is required.
3. In the generated test run's `X3FuseNativeTests` **EnvironmentVariables**, set `X3FUSE_QA_PHYSICAL=1` (or set it in the Test action before building). Run the two named tests **separately**, without parallelism, from a cold QA process, at least three times per format. For example, after making a sibling copy of the generated device `.xctestrun` and adding the opt-in to that copy:

   ```sh
   # OPERATOR ONLY, after checking the QA bundle identifier and device UDID above.
   xcodebuild test-without-building -xctestrun "$QA_XCTESTRUN" -destination "id=$TEST_DEVICE" \
     -only-testing:X3FuseNativeTests/BoundedExportIntegrationTests/testPhysical100MPJPEG \
     -parallel-testing-enabled NO -resultBundlePath "$NEW_JPEG_RESULT"
   # New process, new result path; substitute testPhysical100MPTIFF for the second format.
   ```

   After metadata preparation the test dirties **incompressible process-owned pages** in 8 MiB steps until `os_proc_available_memory()` is at most 1008 MiB. It checks the worker's actual starting headroom is positive and at most 1 GiB. The normal `EngineWorker()` chooses the route. Ballast is held through export, released before verification, and included in the reported total process footprint. This is real headroom, not a changed estimator. If the OS terminates the process, retain the jetsam record and count a failure, not a skip or smaller successful retry.
4. Collect the per-run `report.json` XCTest attachment and `Documents/BoundedQA/<unique-id>/export.{jpg,tif}` from **the QA container only**. Keep successes and failures. Record per run: start and minimum headroom, sampled peak process footprint (including allocator ballast + Core Image), sampled peak allocations on the default Metal device, sampled peak allocated scratch, elapsed seconds, output and source hashes, last phase and error. Physical metrics sample process/GPU at 50 ms, scratch at 500 ms; these are lower bounds, not allocator-level peaks. Collect a separate Instruments Allocations/VM Tracker and Metal System Trace run for CPU/GPU attribution and transient peaks; do not add Metal allocation size to footprint (shared pages may overlap), subtract ballast and call the remainder “exporter-controlled”, or use instrumented timings as the completion measurement. Confirm the **256 MiB exporter-controlled target** against allocation/resource evidence; mark it unverified if unavailable.
5. On a consented high-memory device with the same OS/decoder revision and backend, use the same QA build and fixture, set only `X3FUSE_QA_REFERENCE=1`, and select `testRecordHighMemoryDeviceReference`. It writes JPEG and uncompressed RGB16 TIFF to a new `Documents/BoundedQA/Reference-<uuid>` and rejects bounded output as a reference. The source default recipe and options match the physical runs (default JPEG 95, sRGB, fit off). Retain the guard; do not force high-memory decoding on unsafe hardware. If the exact reference is unavailable, record missing parity evidence. Collect `reference.jpg`, `physical.jpg`, `reference.tif`, `physical.tif` in one folder, then run:

   ```sh
   python3 scripts/test-bounded-export.py sim "$SIM_XCTESTRUN" --compare /path/to/comparison-folder
   ```

   This decodes off-device so verification does not inflate the export's memory figure. Require both outputs at 12500×8000, correct ICC and depth, RGB16 exact/JPEG ≤2 comparison, unchanged original and saved envelope, and one final file per job. Files remain available only in the isolated QA container until collected. Remove that container only with the operator's approval.

**Release evidence requires completed physical exports.** Simulator results, a successful source-spool probe, lower theoretical estimates or a safe pause are not a passed physical gate. This protocol does not claim all RAW decoders are incremental.
