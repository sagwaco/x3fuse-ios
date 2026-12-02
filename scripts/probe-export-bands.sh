#!/bin/bash
# Host Release measurements, not a physical iOS admission test. No simulator/device access.
# Usage: scripts/probe-export-bands.sh SOURCE [ROWS]; reports and private spool stay in build/BoundedQA/decoder.
set -eu
cd "$(dirname "$0")/.."
source=${1:?Supply a DNG, supported camera RAW or raster source}
rows=${2:-32}
dir=build/BoundedQA/decoder
mkdir -p "$dir"
run=$(mktemp -d "$dir/run-XXXXXXXX")
xcrun swiftc -O App/AppleRAW.swift App/ImageSource.swift App/ExportBands.swift App/TIFFExportBands.swift scripts/probe-export-bands.swift -o "$run/probe"
failed=0
for mode in inspect reference native diagnose spool; do
    /usr/bin/time -l "$run/probe" "$mode" "$source" "$rows" "$run/$mode.json" >"$run/$mode.log" 2>&1 || failed=1
done
python3 - "$run" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1]); print(root)
records = {p.stem: json.loads(p.read_text()) for p in root.glob('*.json') if p.stem in ('inspect','reference','native','diagnose','spool')}
for mode, r in sorted(records.items()):
    print(mode, r['physicalFootprintPeakBytes'], 'peak bytes,', round(r['seconds'], 2), 's,', r.get('mismatchedRGBASamples',r['packedSHA256']))
if 'reference' in records and 'spool' in records:
    for k in ('metadata','packedBytes','packedSHA256'):
        if records['spool'][k] != records['reference'][k]: sys.exit('Reference/spool mismatch: '+k)
PY
exit "$failed"
