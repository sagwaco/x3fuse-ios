#!/bin/bash
# After building the engine and running xcodegen: scripts/test-media-workflow.sh [UI smoke .xctestrun]
# Requires the iOS 18.6 runtime (override with SIM_RUNTIME). Never targets an existing device.
# Optional: X3F_MEDIA_RAW_FIXTURE=/path/to/photo.X3F also exercises the DCIM folder picker and Rust RAW renderer.
set -euo pipefail
raw=${X3F_MEDIA_RAW_FIXTURE:-}
if [[ -n "$raw" ]]; then
    [[ $raw == /* ]] || raw="$PWD/$raw"
    if [[ ! -f "$raw" || ! -r "$raw" || $raw != *.[xX]3[fF] ]]; then
        echo 'X3F_MEDIA_RAW_FIXTURE must be a readable .X3F file.' >&2; exit 2
    fi
fi
cd "$(dirname "$0")/.."
run=${1:-}
if [[ -n "$run" && ! -f "$run" ]]; then echo "Missing test run: $run" >&2; exit 2; fi
if [[ -z "$run" && ! -d X3FuseNative.xcodeproj ]]; then echo 'Build the engine and run xcodegen first.' >&2; exit 2; fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/X3Fuse-MediaQA.XXXXXXXX")
uuid=$(uuidgen)
token=${uuid:0:8}
phone=$(xcrun simctl create "X3Fuse-MediaQA-$uuid" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro \
    "${SIM_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-18-6}")
cleanup() {
    xcrun simctl shutdown "$phone" >/dev/null 2>&1 || true
    xcrun simctl delete "$phone"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "Isolated simulator: $phone; results: $tmp/Media.xcresult"
xcrun simctl boot "$phone"
xcrun simctl bootstatus "$phone" -b
if [[ -z "$run" ]]; then
    xcodebuild build-for-testing -project X3FuseNative.xcodeproj -scheme X3FuseNativeUISmoke -configuration Release \
        -destination "id=$phone" -derivedDataPath "$tmp/build" CODE_SIGNING_ALLOWED=NO
    runs=("$tmp"/build/Build/Products/X3FuseNativeUISmoke*.xctestrun)
    run=${runs[0]}
fi
app=$(plutil -extract X3FuseNativeUITests.UITargetAppPath raw "$run")
app="$(dirname "$run")/${app#__TESTROOT__/}"
xcrun simctl install "$phone" "$app"
container=$(xcrun simctl get_app_container "$phone" com.sagwa.X3Fuse.native data)

# Generate two distinct JPEGs using only macOS tools. No external fixtures or Photos library access.
for kind in Photo File; do
    python3 - "$kind" "$tmp/fixture.ppm" <<'PY'
import sys
from pathlib import Path
w, h = 192, 128
pixels = bytes(c for y in range(h) for x in range(w) for c in (x, y, 80 if sys.argv[1] == 'Photo' else 160))
Path(sys.argv[2]).write_bytes(f'P6\n{w} {h}\n255\n'.encode() + pixels)
PY
    sips -s format jpeg "$tmp/fixture.ppm" --out "$tmp/$kind-$token.jpg" >/dev/null
done
# Some runtime versions hang in addmedia after a fresh boot; fail and release the disposable device.
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=120)' \
    xcrun simctl addmedia "$phone" "$tmp/Photo-$token.jpg"
mkdir -p "$container/Documents"
cp "$tmp/File-$token.jpg" "$container/Documents/"
tests=(-only-testing:X3FuseNativeUITests/MediaWorkflowTests)
raw_sha=''
if [[ -n "$raw" ]]; then
    raw_sha=$(shasum -a 256 < "$raw")
    card="$container/Documents/DCIM/100SIGMA"
    mkdir -p "$card"
    cp "$raw" "$card/"
    chmod 444 "$card/${raw##*/}"
else
    tests+=(-skip-testing:X3FuseNativeUITests/MediaWorkflowTests/testFolderPickerImportsRealSigmaRAW)
fi

xcodebuild test-without-building -xctestrun "$run" -destination "id=$phone" \
    -parallel-testing-enabled NO "${tests[@]}" \
    -testLanguage en -testRegion US -resultBundlePath "$tmp/Media.xcresult"

# Independently verify original bytes, saved recipe, and the actual rendered file rather than just UI labels.
container=$(xcrun simctl get_app_container "$phone" com.sagwa.X3Fuse.native data)
python3 - "$container" "$tmp" "$token" "$raw" "${raw_sha%% *}" <<'PY'
import hashlib, json, sys
from pathlib import Path
root, fixtures = map(Path, sys.argv[1:3])
token = sys.argv[3]
assets = {}
for manifest in (root/'Library/Application Support/Assets').glob('*/asset.json'):
    asset = json.loads(manifest.read_bytes())
    assets[asset['name']] = (manifest.parent, asset['sourceName'])
for kind in ['Photo', 'File']:
    name = f'{kind}-{token}.jpg'
    directory, source = assets[name]
    assert (directory/source).read_bytes() == (fixtures/name).read_bytes(), f'Original bytes changed: {name}'
    if kind == 'Photo':
        saved = json.loads((directory/'native-edits.json').read_bytes())['document']
        assert json.loads(saved['recipe'])['exposure'] != 0, 'Edited exposure was not persisted'
    else:
        assert (root/'Documents'/name).read_bytes() == (fixtures/name).read_bytes(), 'Files source changed'
if sys.argv[4]:
    raw = Path(sys.argv[4])
    directory, source = assets[raw.name]
    for path in (raw, root/'Documents/DCIM/100SIGMA'/raw.name, directory/source):
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for chunk in iter(lambda: stream.read(1 << 20), b''):
                digest.update(chunk)
        assert digest.hexdigest() == sys.argv[5], f'RAW source bytes changed: {path.name}'
    saved = json.loads((directory/'native-edits.json').read_bytes())['document']
    assert saved['revision'] > 1 and json.loads(saved['recipe'])['exposure'] != 0, 'RAW edit was not persisted'
    print(f'Verified nested DCIM RAW edit and three original SHA-256 digests: {sys.argv[5]}')
PY
outputs=("$container"/Documents/Exports/Photo-"$token"-*.jpg)
[[ ${#outputs[@]} == 1 && -f "${outputs[0]}" ]]
sips -g format -g pixelWidth -g pixelHeight "${outputs[0]}" > "$tmp/export-info.txt"
grep -q 'format: jpeg' "$tmp/export-info.txt"
grep -q 'pixelWidth: 192$' "$tmp/export-info.txt"
grep -q 'pixelHeight: 128$' "$tmp/export-info.txt"
sips -s format png "${outputs[0]}" --out "$tmp/decoded.png" >/dev/null
rm -rf "$tmp/build"
echo "Verified Photos and Files originals, edited recipe, and decoded 192x128 JPEG. Results: $tmp/Media.xcresult"
