# SPDX-License-Identifier: CC-BY-NC-4.0
# make-final-patch2.py - package: wem(audio) + video1(notice) + video2(new video) -> patch_N + .stream
#
# Usage (run from anywhere inside the package):
#   python src\make-final-patch2.py --wem <audio.wem> --v2 <video2.bk2>
#        [--v1 <video1.stream>] [--base <base container>] [--out <out dir>] [--num <N>]
#        [--rad-encoder <radvideo64.exe> --bink-dll <bink2w64.dll>]
#
# Options:
#   --wem   required: Wwise-converted wem audio (replaces WAV region). Stops if missing.
#   --v2    required: new intro video (.bk2, bink2c /V6344, default flags=0x40012)
#   --rad-encoder and --bink-dll together require a verified 0x08040012 video.
#   --v1    optional: video1 (vanilla notice). Default: assets\83cc35d311ee2648.stream
#   --base  optional: base container. Default: assets\9ba626afa44a3aa3.patch_0 (7-entry)
#   --out   optional: output dir (default: current dir)
#   --num   optional: patch number N, default 0 (writes 9ba626afa44a3aa3.patch_N / .patch_N.stream)
#
# How: use the base container, update the key fields, reassemble the stream as
#      "wem + pad16 + video1 + pad16 + video2".
import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

# ---- locate package root (this file lives in <package>\src\) ----
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
KIT_ROOT   = os.path.abspath(os.path.join(SCRIPT_DIR, '..'))

# default assets (overridable via --v1/--base)
DEFAULT_V1    = os.path.join(KIT_ROOT, 'assets', '83cc35d311ee2648.stream')
DEFAULT_BASE  = os.path.join(KIT_ROOT, 'assets', '9ba626afa44a3aa3.patch_0')

COPY_BLOCK_SIZE = 1024 * 1024
U32 = struct.Struct('<I')
BK2_HEADER_SIZE = 0x50
HD2_BK2_FLAGS = 0x40012
EXTENDED_FLAGS = 0x08040012
RAD_BUILDS = Path(KIT_ROOT) / 'tools' / 'rad-builds.json'
BINKTEST = Path(KIT_ROOT) / 'tools' / 'binktest' / 'binktest.exe'


def pad16(n):
    return (n + 15) & ~15


def media_length(source, magic, error):
    length = os.fstat(source.fileno()).st_size
    if source.read(len(magic)) != magic:
        raise ValueError(error)
    source.seek(0)
    return length


def verify_video2_header(source, label, expected_flags=HD2_BK2_FLAGS):
    header = source.read(BK2_HEADER_SIZE)
    if len(header) < BK2_HEADER_SIZE:
        raise ValueError(f'{label} header is too short')
    if header[:4] != b'KB2n':
        raise ValueError(f'{label} must be BINK2 (KB2n)')
    frames, = U32.unpack_from(header, 0x08)
    if frames == 0:
        raise ValueError(f'{label} has zero frames')
    flags, = U32.unpack_from(header, 0x24)
    if flags != expected_flags:
        raise ValueError(f'{label} has flags 0x{flags:08X}, expected 0x{expected_flags:X}')
    return header


def video2_length(source):
    length = os.fstat(source.fileno()).st_size
    verify_video2_header(source, 'video2')
    source.seek(0)
    return length


def sha256(source):
    digest = hashlib.sha256()
    for block in iter(lambda: source.read(COPY_BLOCK_SIZE), b''):
        digest.update(block)
    return digest.hexdigest()


def verify_extended_encoder(encoder):
    builds = json.loads(RAD_BUILDS.read_text(encoding='utf-8-sig'))
    if not isinstance(builds, list) or not all(isinstance(row, dict) for row in builds):
        raise ValueError('invalid RAD build list')
    with open(encoder, 'rb') as source:
        digest = sha256(source)
    matches = [row for row in builds if row.get('sha256') == digest]
    if (len(matches) != 1 or matches[0].get('version') not in ('2026.11', '2026.12')
            or matches[0].get('flags') != f'0x{EXTENDED_FLAGS:08X}'):
        raise ValueError('extended video2 requires a tested RAD 2026.11 or 2026.12 encoder (SHA-256)')


def verify_extended_index(source, header, length):
    size, frames, largest, capacity, width, height, rate, divisor, _, tracks = struct.unpack_from('<10I', header, 4)
    if size + 8 != length or frames != capacity or frames > 1000000 or tracks > 1:
        raise ValueError('invalid extended video2 size, frame count or audio tracks')
    if not (0 < width <= 32767 and 0 < height <= 32767 and rate and divisor):
        raise ValueError('invalid extended video2 dimensions or frame rate')

    # The 32-byte extension precedes the optional audio descriptors.
    # RAD writes 12 bytes per track. These are separate from the WEM.
    index_start = BK2_HEADER_SIZE + tracks * 12
    source.seek(index_start)
    first = index_start + (frames + 1) * U32.size
    if not 0 < largest <= length - first:
        raise ValueError('invalid extended video2 index size or largest frame')
    previous = 0
    for index in range(frames + 1):
        entry = source.read(U32.size)
        if len(entry) != U32.size:
            raise ValueError('truncated extended video2 index')
        offset = U32.unpack(entry)[0] & ~3
        if ((index == 0 and offset != first) or offset > length
                or (index and not 0 < offset - previous <= largest)):
            raise ValueError(f'invalid extended video2 index entry {index}')
        previous = offset
    if previous != length:
        raise ValueError('extended video2 index does not end at the file boundary')
    return frames


def decode_extended_video(video, dll, frames):
    if not Path(dll).is_file() or not Path(dll).stat().st_size:
        raise ValueError('extended video2 requires the game bink2w64.dll')
    # Keep the supplied DLL next to a private copy of the verifier, as in build-mod.ps1.
    with tempfile.TemporaryDirectory(prefix='hd2_decode_') as work:
        verifier = shutil.copyfile(BINKTEST, Path(work) / 'binktest.exe')
        shutil.copyfile(dll, Path(work) / 'bink2w64.dll')
        try:
            result = subprocess.run([str(verifier), os.path.abspath(video)], cwd=work,
                                    capture_output=True, timeout=3600,
                                    creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        except subprocess.TimeoutExpired as exc:
            raise ValueError('extended video2 full-frame decode timed out') from exc
    expected = f'HD2_DECODE_OK frames={frames} total={frames}'.encode('ascii')
    lines = result.stdout.splitlines()
    if (result.returncode or result.stderr or lines[-1:] != [expected]
            or [line for line in lines if line.startswith(b'HD2_DECODE_')] != [expected]):
        raise ValueError(f'extended video2 full-frame decode failed or incomplete (exit {result.returncode})')
    print(f'extended video2: {frames}/{frames} frames decoded')


def verify_extended_video(source, encoder, dll):
    length = os.fstat(source.fileno()).st_size
    header = verify_video2_header(source, 'video2', EXTENDED_FLAGS)
    frames = verify_extended_index(source, header, length)
    verify_extended_encoder(encoder)
    # Bind the staged bytes to the input as it was before native decoding.
    source.seek(0)
    digest = sha256(source)
    decode_extended_video(source.name, dll, frames)
    source.seek(0)
    return length, digest


def write_checked(destination, data):
    if destination.write(data) != len(data):
        raise OSError(f'short write to {destination.name}')


def copy_media(source, destination, length):
    remaining = length
    while remaining:
        chunk = source.read(min(remaining, COPY_BLOCK_SIZE))
        if not chunk:
            raise OSError(f'input became shorter while reading: {source.name}')
        write_checked(destination, chunk)
        remaining -= len(chunk)
    if source.read(1):
        raise OSError(f'input grew while reading: {source.name}')


def update_patch(base, fields):
    patch = bytearray(Path(base).read_bytes())
    for offset, value, label in fields:
        if offset + U32.size > len(patch):
            raise ValueError(f'base container is too short for {label} at 0x{offset:04X}')
        if not 0 <= value <= 0xFFFFFFFF:
            raise ValueError(f'{label} exceeds the unsigned 32-bit range: {value}')
        old, = U32.unpack_from(patch, offset)
        U32.pack_into(patch, offset, value)
        print(f'  {label} 0x{offset:04X}: 0x{old:08X} -> 0x{value:08X}')
    return patch


def verify_patch(path, length, fields):
    with open(path, 'rb') as patch:
        if patch.seek(0, os.SEEK_END) != length:
            raise ValueError('written patch has the wrong length')
        for offset, value, label in fields:
            patch.seek(offset)
            if patch.read(U32.size) != U32.pack(value):
                raise ValueError(f'written patch has the wrong {label} at 0x{offset:04X}')


def verify_stream(path, length, v1_off, v2_off, extended_digest=None):
    with open(path, 'rb') as stream:
        if stream.seek(0, os.SEEK_END) != length:
            raise ValueError('written stream has the wrong length')
        for offset, magic in ((0, b'RIFF'), (v1_off, b'KB2n')):
            stream.seek(offset)
            if stream.read(len(magic)) != magic:
                raise ValueError(f'written stream has the wrong magic at 0x{offset:X}')
        stream.seek(v2_off)
        flags = EXTENDED_FLAGS if extended_digest is not None else HD2_BK2_FLAGS
        verify_video2_header(stream, 'written stream video2', flags)
        if extended_digest is not None:
            stream.seek(v2_off)
            if sha256(stream) != extended_digest:
                raise ValueError('written stream video2 SHA-256 mismatch')


def stage_package(args, patch_path, stream_path):
    with open(args.wem, 'rb') as wem, open(args.v1, 'rb') as v1, open(args.v2, 'rb') as v2:
        wav_len = media_length(wem, b'RIFF', 'wem must be RIFF (Wwise vorbis)')
        v1_len = media_length(v1, b'KB2n', 'video1 must be BINK2 (KB2n)')
        extended_digest = None
        if args.rad_encoder is None:
            v2_len = video2_length(v2)
        else:
            v2_len, extended_digest = verify_extended_video(v2, args.rad_encoder, args.bink_dll)

        v1_off = pad16(wav_len)
        v2_off = pad16(v1_off + v1_len)
        stream_len = v2_off + v2_len
        print(f'wem(WAV): {wav_len} (0x{wav_len:X})')
        print(f'video1 offset: 0x{v1_off:X}, size {v1_len}')
        print(f'video2 offset: 0x{v2_off:X}, size {v2_len}')
        print(f'stream: {stream_len}')

        fields = [
            (0x0104, wav_len, 'WAV size'),
            (0x0308, wav_len, 'WAV size (copy)'),
            *((offset, v1_off, 'video1 offset ref') for offset in (0x0130, 0x0180, 0x01D0, 0x0220, 0x0270)),
            (0x0294, v1_len, 'video1 size'),
            (0x02C0, v2_off, 'video2 offset'),
            (0x02E4, v2_len, 'video2 size'),
        ]
        patch = update_patch(args.base, fields)
        with open(patch_path, 'wb') as destination:
            write_checked(destination, patch)
        with open(stream_path, 'wb') as destination:
            copy_media(wem, destination, wav_len)
            write_checked(destination, bytes(v1_off - wav_len))
            copy_media(v1, destination, v1_len)
            write_checked(destination, bytes(v2_off - v1_off - v1_len))
            copy_media(v2, destination, v2_len)

    verify_patch(patch_path, len(patch), fields)
    verify_stream(stream_path, stream_len, v1_off, v2_off, extended_digest)
    return len(patch), stream_len


def check_output_paths(outputs, inputs):
    for output in outputs:
        if output.is_dir():
            raise ValueError(f'output path is a directory: {output}')
        if output.exists() and any(output.samefile(source) for source in inputs):
            raise ValueError(f'output path matches an input file: {output}')


def replace_outputs(staged_patch, staged_stream, out_patch, out_stream, previous_patch):
    # Only the patch needs a backup since replacing the stream commits the pair.
    had_patch = os.path.lexists(out_patch)
    if had_patch:
        os.replace(out_patch, previous_patch)

    patch_replaced = False
    try:
        os.replace(staged_patch, out_patch)
        patch_replaced = True
        os.replace(staged_stream, out_stream)
    except OSError:
        if had_patch:
            try:
                os.replace(previous_patch, out_patch)
            except OSError as exc:
                message = f'could not restore {out_patch}. Previous patch saved at {previous_patch}.'
                raise OSError(f'{message} {exc}') from exc
        elif patch_replaced:
            out_patch.unlink()
        raise

    if had_patch:
        previous_patch.unlink()


def package(args):
    if (args.rad_encoder is None) != (args.bink_dll is None):
        raise ValueError('extended video2 requires both --rad-encoder and --bink-dll')
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    patch_name = f'9ba626afa44a3aa3.patch_{args.num}'
    out_patch = out / patch_name
    out_stream = out / (patch_name + '.stream')

    # The staging directory also serializes writers to the same output pair.
    stage = out / ('.' + patch_name + '.packaging')
    try:
        stage.mkdir()
    except FileExistsError:
        raise ValueError(f'packaging directory already exists: {stage}') from None

    staged_patch = stage / out_patch.name
    staged_stream = stage / out_stream.name
    previous_patch = stage / 'previous.patch'
    try:
        inputs = (args.base, args.wem, args.v1, args.v2)
        if args.rad_encoder is not None:
            inputs += (args.rad_encoder, args.bink_dll, RAD_BUILDS, BINKTEST)
        check_output_paths((out_patch, out_stream), inputs)
        patch_len, stream_len = stage_package(args, staged_patch, staged_stream)
        replace_outputs(staged_patch, staged_stream, out_patch, out_stream, previous_patch)
    finally:
        for staged in (staged_patch, staged_stream):
            if staged.exists():
                staged.unlink()
        if not os.path.lexists(previous_patch):
            stage.rmdir()

    print(f'WROTE: {out_patch} ({patch_len})')
    print(f'WROTE: {out_stream} ({stream_len})')
    print('OK all checks passed')


def main():
    ap = argparse.ArgumentParser(description='HD2 intro media pack packager', allow_abbrev=False)
    ap.add_argument('--wem',  default=None, help='Wwise wem audio (replaces WAV region); stops if missing')
    ap.add_argument('--v2',   required=True, help='new intro video .bk2 (bink2c /V6344, default flags=0x40012)')
    ap.add_argument('--rad-encoder', help='tested radvideo64.exe for extended 0x08040012 video only')
    ap.add_argument('--bink-dll', help='game bink2w64.dll for mandatory full-frame decode with --rad-encoder')
    ap.add_argument('--v1',   default=DEFAULT_V1, help='video1 (vanilla notice)')
    ap.add_argument('--base', default=DEFAULT_BASE, help='base container (7-entry)')
    ap.add_argument('--out',  default='.', help='output dir (default: current dir)')
    ap.add_argument('--num',  type=int, default=0, help='patch number (default 0)')
    args = ap.parse_args()

    if args.wem is None or not os.path.exists(args.wem):
        print('ERROR: no wem audio provided.')
        print('  Provide a valid wem or build one from the source video audio track.')
        print('    1) ffmpeg -i "source-video.mp4" -vn -c:a pcm_s16le -ar 48000 -ac 2 "audio.wav"')
        print('    2) WwiseConsole converts the WAV to wem (Vorbis).')
        sys.exit(1)
    if not os.path.exists(args.v2):    print('ERROR: v2 not found: ' + args.v2);    sys.exit(1)
    if not os.path.exists(args.v1):
        print('ERROR: video1 (vanilla notice) not found: ' + args.v1)
        print('Hint: use --v1 to point at your file.')
        sys.exit(1)
    if not os.path.exists(args.base):
        print('ERROR: base container not found: ' + args.base)
        print('Hint: use --base to point at a 7-entry container.')
        sys.exit(1)

    try:
        package(args)
    except (OSError, ValueError) as exc:
        print(f'ERROR: {exc}')
        sys.exit(1)


if __name__ == '__main__':
    main()
