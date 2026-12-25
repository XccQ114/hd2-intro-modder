# SPDX-License-Identifier: CC-BY-NC-4.0
# make-final-patch2.py - package: wem(audio) + video1(notice) + video2(new video) -> patch_N + .stream
#
# Usage (run from anywhere inside the package):
#   python src\make-final-patch2.py --wem <audio.wem> --v2 <video2.bk2>
#        [--v1 <video1.stream>] [--base <base container>] [--out <out dir>] [--num <N>]
#
# Options:
#   --wem   required: Wwise-converted wem audio (replaces WAV region). Stops if missing.
#   --v2    required: new intro video (.bk2, bink2c /V6344, flags=0x40012)
#   --v1    optional: video1 (vanilla notice). Default: assets\83cc35d311ee2648.stream
#   --base  optional: base container. Default: assets\9ba626afa44a3aa3.patch_0 (7-entry)
#   --out   optional: output dir (default: current dir)
#   --num   optional: patch number N, default 0 (writes 9ba626afa44a3aa3.patch_N / .patch_N.stream)
#
# How: use the base container, update the key fields, reassemble the stream as
#      "wem + pad16 + video1 + pad16 + video2".
import argparse
import os
import struct
import sys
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


def pad16(n):
    return (n + 15) & ~15


def media_length(source, magic, error):
    length = os.fstat(source.fileno()).st_size
    if source.read(len(magic)) != magic:
        raise ValueError(error)
    source.seek(0)
    return length


def verify_video2_header(source, label):
    header = source.read(BK2_HEADER_SIZE)
    if len(header) < BK2_HEADER_SIZE:
        raise ValueError(f'{label} header is too short')
    if header[:4] != b'KB2n':
        raise ValueError(f'{label} must be BINK2 (KB2n)')
    frames, = U32.unpack_from(header, 0x08)
    if frames == 0:
        raise ValueError(f'{label} has zero frames')
    flags, = U32.unpack_from(header, 0x24)
    if flags != HD2_BK2_FLAGS:
        raise ValueError(f'{label} has flags 0x{flags:08X}, expected 0x{HD2_BK2_FLAGS:X}')


def video2_length(source):
    length = os.fstat(source.fileno()).st_size
    verify_video2_header(source, 'video2')
    source.seek(0)
    return length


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


def verify_stream(path, length, v1_off, v2_off):
    with open(path, 'rb') as stream:
        if stream.seek(0, os.SEEK_END) != length:
            raise ValueError('written stream has the wrong length')
        for offset, magic in ((0, b'RIFF'), (v1_off, b'KB2n')):
            stream.seek(offset)
            if stream.read(len(magic)) != magic:
                raise ValueError(f'written stream has the wrong magic at 0x{offset:X}')
        stream.seek(v2_off)
        verify_video2_header(stream, 'written stream video2')


def stage_package(args, patch_path, stream_path):
    with open(args.wem, 'rb') as wem, open(args.v1, 'rb') as v1, open(args.v2, 'rb') as v2:
        wav_len = media_length(wem, b'RIFF', 'wem must be RIFF (Wwise vorbis)')
        v1_len = media_length(v1, b'KB2n', 'video1 must be BINK2 (KB2n)')
        v2_len = video2_length(v2)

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
    verify_stream(stream_path, stream_len, v1_off, v2_off)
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
        check_output_paths((out_patch, out_stream), (args.base, args.wem, args.v1, args.v2))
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
    ap = argparse.ArgumentParser(description='HD2 intro media pack packager')
    ap.add_argument('--wem',  default=None, help='Wwise wem audio (replaces WAV region); stops if missing')
    ap.add_argument('--v2',   required=True, help='new intro video .bk2 (bink2c /V6344, flags=0x40012)')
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
