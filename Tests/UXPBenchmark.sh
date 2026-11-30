#!/bin/sh
set -eu

project=$(cd "$(dirname "$0")/.." && pwd)
python3 - "$project" "$@" <<'PY'
import argparse
import pathlib
import platform
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib


project = pathlib.Path(sys.argv[1])
parser = argparse.ArgumentParser(prog='UXPBenchmark.sh')
parser.add_argument('executable', type=pathlib.Path, nargs='?',
                    default=project / '.build/PluginCraft.app/Contents/MacOS/PluginCraft')
parser.add_argument('runs', type=int, nargs='?', default=5)
parser.add_argument('--large', action='store_true', help='also benchmark a 6000×4000 canvas')
args = parser.parse_args(sys.argv[2:])
app = args.executable.resolve()
if args.runs < 1:
    parser.error('runs must be positive')
if not app.is_file():
    parser.error(f'{app} does not exist. Build PluginCraft with ./build.sh first.')


def png_chunk(kind, payload):
    return struct.pack('>I', len(payload)) + kind + payload + struct.pack('>I', zlib.crc32(kind + payload))


def write_fixture(path, width, height):
    # Deterministic RGBA tile with varied color and alpha, repeated across the image.
    pixel_rows = []
    for row in range(min(64, height)):
        tile = bytes(channel for col in range(64)
                     for channel in (col * 4, row * 4, (col + row) * 2, 255 - col * 3))
        pixel_rows.append(b'\0' + (tile * ((width + 63) // 64))[:width * 4])
    rows = b''.join(pixel_rows[index % len(pixel_rows)] for index in range(height))
    path.write_bytes(b'\x89PNG\r\n\x1a\n'
                     + png_chunk(b'IHDR', struct.pack('>2I5B', width, height, 8, 6, 0, 0, 0))
                     + png_chunk(b'sRGB', b'\0') + png_chunk(b'IDAT', zlib.compress(rows))
                     + png_chunk(b'IEND', b''))


with tempfile.TemporaryDirectory(prefix='plugincraft-bench-') as temp:
    work = pathlib.Path(temp)
    package, source, output = (work / name for name in ('Invert.ccx', 'input.png', 'output.png'))
    with zipfile.ZipFile(package, 'w', zipfile.ZIP_DEFLATED) as archive:
        for asset in ('manifest.json', 'main.js'):
            archive.write(project / 'Examples/Invert' / asset, asset)

    print(f'Invert CCX, end-to-end CLI on macOS {platform.mac_ver()[0]} {platform.machine()}')
    print(f'1 warmup and {args.runs} measured runs per image')
    sizes = [(256, 256), (2000, 2000)]
    if args.large:
        sizes.append((6000, 4000))
    for width, height in sizes:
        write_fixture(source, width, height)
        samples = []
        for index in range(args.runs + 1):
            start = time.perf_counter()
            result = subprocess.run([app, '--run-ccx', package, source, output],
                                    capture_output=True, text=True, timeout=30)
            duration = (time.perf_counter() - start) * 1000
            if result.returncode != 0 or not output.is_file():
                raise SystemExit(f'{width}x{height} run {index + 1} failed: {result.stderr.strip()}')
            output.unlink()
            if index:
                samples.append(duration)
        print(f'{width}x{height}: median {statistics.median(samples):.1f} ms '
              f'(min {min(samples):.1f}, max {max(samples):.1f})')
PY
