#!/usr/bin/env python3
"""Generate an oriented Display P3 100 MP panorama, or run the integrated tests on a *new simulator*."""
import argparse
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tempfile
import uuid


CLASS = "X3FuseNativeTests/BoundedExportIntegrationTests"
BUNDLE = "com.sagwa.X3Fuse.native"
LEICA = "03e4ccf7c303c3f3fb8ad9f89b47a0868bc3b1772a33d316bca30a9795151c3b"
CHART = "af56458d3cc578907fb409fe5d894b16d446b283ca658432f9034ad615df6ef7"


def panorama(path, w=20000, h=5000):
    """Classic TIFF RGB8, one row per strip. Offset the texture each row to reveal seams and mirror mistakes."""
    profile = Path("/System/Library/ColorSync/Profiles/Display P3.icc").read_bytes()
    fields = [(256, 4, [w]), (257, 4, [h]), (258, 3, [8]*3), (259, 3, [1]), (262, 3, [2]),
              (273, 4, [0]*h), (274, 3, [6]), (277, 3, [3]), (278, 4, [1]), (279, 4, [3*w]*h),
              (284, 3, [1]), (34675, 7, profile)]

    def header(start):
        entries, extra = bytearray(), bytearray()
        offset = 8+2+12*len(fields)+4
        for tag, kind, values in fields:
            if tag == 273:
                values = [start + y*w*3 for y in range(h)]
            data = values if kind == 7 else struct.pack(f"<{len(values)}{'H' if kind == 3 else 'I'}", *values)
            entries.extend(struct.pack("<HHI", tag, kind, len(values)))
            if len(data) <= 4:
                entries.extend(data.ljust(4, b'\0'))
            else:
                entries.extend(struct.pack("<I", offset+len(extra)))
                extra.extend(data)
                if len(extra) % 2:
                    extra.append(0)
        return b'II*\0\x08\0\0\0'+struct.pack('<H', len(fields))+entries+b'\0'*4+extra

    # Saturated red and green give signed/above-white extended-linear sRGB. Change both row and column phase.
    ribbon = bytes(c for x in range(w+512) for c in (255 if x%2 else x%251, (x//11)%256, (x*37)%256))
    with path.open('xb') as out:
        out.write(header(len(header(0))))
        for y in range(h):
            x = (y*23 + y//19) % 512
            row = bytearray(ribbon[3*x:3*(x+w)])
            mark = 3*((y*17) % w)
            row[mark:mark+3] = bytes((0, 255, (y//7)%256))
            out.write(row)
    print(f"{w}x{h}, EXIF 6, {path}, SHA-256 {sha256(path)}", flush=True)


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def verify_recovery(container, evidence, original, before_recipe):
    """Off-device oracle: libtiff reverses ZIP and the horizontal predictor, one strip at a time."""
    import ctypes as c
    import ctypes.util
    import json
    proof = json.loads(evidence.read_bytes())
    files = list((container/'Documents/Exports').iterdir())
    if len(files) != 1 or files[0].name != proof['output'] or not files[0].name.endswith(proof['item']+'.tif'):
        raise ValueError(f'Expected exactly the single published TIFF from the interrupted job: {files}')
    jobs = container/'Library/Application Support/ExportJobs'
    if jobs.exists() and any(jobs.iterdir()):
        raise ValueError('Completed job or scratch still present')
    if (not 0 < proof['committedSourceRows'] < 8000 or not 0 < proof['committedDevelopedRows'] < 8000 or
            not 8192 < proof['encodingPartialBytesSeen'] <= proof['encodingPartialBytesStopped'] < files[0].stat().st_size):
        raise ValueError('Insufficient evidence of interruption within all three phases')
    assets = list((container/'Library/Application Support/Assets').glob('*/asset.json'))
    [asset] = [m.parent for m in assets if json.loads(m.read_bytes())['name'] == 'ColorChart100MP.dng']
    recipe = asset/'native-edits.json'
    if (sha256(recipe) if recipe.exists() else 'absent') != before_recipe:
        raise ValueError('The on-disk saved recipe changed')
    if sha256(original) != CHART or sha256(asset/'source.dng') != CHART:
        raise ValueError('Original or imported DNG changed')
    lib = ctypes.util.find_library('tiff')
    if not lib:
        raise RuntimeError('verify-recovery needs host libtiff (for example, Homebrew libtiff)')
    tiff = c.CDLL(lib)
    tiff.TIFFOpen.argtypes = [c.c_char_p,c.c_char_p]; tiff.TIFFOpen.restype = c.c_void_p
    tiff.TIFFGetField.argtypes = [c.c_void_p,c.c_uint32]
    tiff.TIFFNumberOfStrips.argtypes = [c.c_void_p]; tiff.TIFFNumberOfStrips.restype = c.c_uint32
    tiff.TIFFStripSize64.argtypes = [c.c_void_p]; tiff.TIFFStripSize64.restype = c.c_uint64
    tiff.TIFFReadEncodedStrip.argtypes = [c.c_void_p,c.c_uint32,c.c_void_p,c.c_ssize_t]; tiff.TIFFReadEncodedStrip.restype = c.c_ssize_t
    tiff.TIFFClose.argtypes = [c.c_void_p]
    handle = tiff.TIFFOpen(os.fsencode(files[0]), b'r')
    if not handle:
        raise ValueError('libtiff rejected exported file')
    digest = hashlib.sha256(); size = 0
    try:
        for tag, kind, expected in [(256,c.c_uint32,12500),(257,c.c_uint32,8000),(258,c.c_uint16,16),
                                    (259,c.c_uint16,8),(262,c.c_uint16,2),(274,c.c_uint16,1),(277,c.c_uint16,3),(317,c.c_uint16,2)]:
            value = kind()
            if not tiff.TIFFGetField(handle,tag,c.byref(value)) or value.value != expected:
                raise ValueError(f'Unexpected TIFF tag {tag}: {value.value}, expected {expected}')
        cap = tiff.TIFFStripSize64(handle)
        if not 0 < cap <= 32 << 20:
            raise ValueError(f'Invalid TIFF strip size {cap}')
        buf = c.create_string_buffer(cap)
        for i in range(tiff.TIFFNumberOfStrips(handle)):
            n = tiff.TIFFReadEncodedStrip(handle,i,buf,cap)
            if not 0 < n <= cap:
                raise ValueError(f'Truncated TIFF strip {i}')
            digest.update(memoryview(buf).cast('B')[:n]); size += n
    finally:
        tiff.TIFFClose(handle)
    if size != 12500*8000*6 or digest.hexdigest() != proof['developedSHA256']:
        raise ValueError('Decoded TIFF does not match the independently observed committed RGB16 spool')
    print(json.dumps({'output':files[0].name, 'outputSHA256':sha256(files[0]), 'decodedRGB16SHA256':digest.hexdigest(),
                      'decodedBytes':size,'originalAndCopySHA256':CHART,'savedRecipeSHA256':before_recipe}, indent=2))


def sim(*args, capture=False):
    return subprocess.run(['xcrun', 'simctl', *map(str, args)], check=True, text=True,
                          stdout=subprocess.PIPE if capture else None).stdout


def run(args):
    with args.xctestrun.open('rb') as f:
        plan = plistlib.load(f)
    # Both legacy and Xcode 16/26 .xctestrun layouts.
    targets = [plan.get('X3FuseNativeTests', {})] + [t for c in plan.get('TestConfigurations', [])
                                                      for t in c['TestTargets'] if t['BlueprintName'] == 'X3FuseNativeTests']
    app = next((t['TestHostPath'] for t in targets if 'TestHostPath' in t), None)
    if not app or not app.startswith('__TESTROOT__/') or not app.endswith('.app'):
        raise SystemExit('Supply a generated simulator X3FuseNative unit-test .xctestrun.')
    app = args.xctestrun.resolve().parent / app.removeprefix('__TESTROOT__/')
    fixtures = [(args.leica, 'L1003185.DNG', LEICA), (args.chart, 'ColorChart100MP.dng', CHART),
                (args.panorama, 'Panorama20000x5000.tif', None)]
    fixtures = [(p, name, digest) for p, name, digest in fixtures if p]
    for path, _, expected in fixtures:
        if not path.is_file() or (expected and expected != sha256(path)):
            raise SystemExit(f'Missing or unrecognized fixture: {path}')
    base = Path('build/BoundedQA/accept'); base.mkdir(parents=True, exist_ok=True)
    result = Path(tempfile.mkdtemp(prefix='sim-', dir=base)).resolve() / 'Acceptance.xcresult'
    device = sim('create', 'X3Fuse-BoundedQA-'+str(uuid.uuid4()), 'com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro',
                 args.runtime, capture=True).strip()
    print(f'Disposable simulator: {device}; result: {result}', flush=True)
    try:
        sim('boot', device); sim('bootstatus', device, '-b'); sim('install', device, app)
        container = Path(sim('get_app_container', device, BUNDLE, 'data', capture=True).strip())
        folder = container / 'Documents/BoundedQA'; folder.mkdir(parents=True)
        for path, name, expected in fixtures:
            shutil.copyfile(path, folder/name)
            if expected and sha256(folder/name) != expected:
                raise RuntimeError(f'Copy changed: {name}')
        if args.compare:
            (folder/'Compare').mkdir()
            for stem in ('reference','physical'):
                for ext in ('tif','jpg'):
                    name = f'{stem}.{ext}'
                    shutil.copyfile(args.compare/name, folder/'Compare'/name)
        test = CLASS + ('/testCompareCapturedPhysicalOutputsOnHighMemoryHost' if args.compare else '')
        with ExitStack() as cleanup:
            if args.small_disk:
                # Fixed-size NEW FS, no user-supplied mountpoint or detach target. Opt-in only.
                image = result.parent/'small.sparseimage'
                mount = result.parent/('X3FuseQA-mount-'+str(uuid.uuid4()))
                mount.mkdir()
                subprocess.run(['hdiutil','create','-size','96m','-type','SPARSE','-fs','HFS+',
                                '-volname','X3FuseQA-'+str(uuid.uuid4())[:8],str(image)], check=True)
                subprocess.run(['hdiutil','attach','-nobrowse','-noautoopen','-mountpoint',str(mount),str(image)], check=True)
                cleanup.callback(subprocess.run, ['hdiutil','detach',str(mount)], check=True)
                if mount.stat().st_dev == result.parent.stat().st_dev:
                    raise RuntimeError('Refusing to run disk QA: target is not a new mount')
                (mount/'.boundedqa-mount').write_text(mount.name)
                (folder/'SmallVolume').write_text(str(mount))
                test = CLASS+'/testActualLowVolumeAfterLastSourceBandPausesAndResumes'
            subprocess.run(['xcodebuild', 'test-without-building', '-xctestrun', str(args.xctestrun), '-destination',
                            'id='+device, '-parallel-testing-enabled', 'NO', '-only-testing:'+test,
                            '-resultBundlePath', str(result)], check=True)
        print('Read .xcresult skips: absent fixtures or unavailable decoders are NOT successful gates.')
    finally:
        try:
            sim('shutdown', device)
        finally:
            sim('delete', device)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='action', required=True)
    make = commands.add_parser('panorama'); make.add_argument('output', type=Path)
    verify = commands.add_parser('verify-recovery', help='read-only independent check after the three-process-interruption UI test')
    for key in ('container','evidence','original'):
        verify.add_argument(key, type=Path)
    verify.add_argument('--before-recipe', default='absent', help='native-edits.json SHA before export, or absent for a freshly seeded default recipe')
    runner = commands.add_parser('sim'); runner.add_argument('xctestrun', type=Path)
    mode = runner.add_mutually_exclusive_group()
    mode.add_argument('--compare', type=Path, help='only compare captured reference and physical .jpg/.tif pairs in this folder')
    mode.add_argument('--small-disk', action='store_true', help='only test a storage pause on a new 96 MiB HFS+ disk image')
    for key in ('leica', 'chart', 'panorama'):
        runner.add_argument('--'+key, type=Path)
    runner.add_argument('--runtime', default=os.environ.get('SIM_RUNTIME', 'com.apple.CoreSimulator.SimRuntime.iOS-18-6'))
    options = parser.parse_args()
    if options.action == 'verify-recovery':
        verify_recovery(options.container, options.evidence, options.original, options.before_recipe)
    elif options.action == 'panorama':
        panorama(options.output)
    else:
        run(options)
