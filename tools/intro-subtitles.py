# SPDX-License-Identifier: CC-BY-NC-4.0
"""Generate an optional, text-only HD2 recruitment video subtitle patch."""

import argparse
from bisect import bisect_right
from collections import Counter
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import io
import os
from pathlib import Path
import re
import runpy
import stat
import struct
import sys
from types import SimpleNamespace
from typing import NamedTuple


ARCHIVE = '9ba626afa44a3aa3'
PATCH_NAME = ARCHIVE + '.patch_1'
BUILD = '27243501'
INDEX_HASH = 'ee2c47d056bb74657e0526cfbe77ba0e17be317ae76a35e832e1c9aa90f9cfa6'
STRINGS_TYPE = 0x0D972BAB10B40FD3
CUE_ID = 0xE7E443A0
ARCHIVE_MAGIC = 0xF0000011
STRINGS_MAGIC = 0x3E85F3AE
MAIN_PATCH = re.compile(r'[0-9a-f]{16}\.patch_[0-9]+', re.IGNORECASE)
TIMING = re.compile(rb'\{[0-9]{1,2}\.[0-9]{2}->[0-9]{1,2}\.[0-9]{2}\}')
U32 = struct.Struct('<I')
TYPE_ROW = struct.Struct('<IIQIIII')
FILE_ROW = struct.Struct('<7Q6I')
HEADER_SIZE = 72
# Fixed header fields used by the project's known-good video patch template.
PATCH_HEADER_TAIL = bytes.fromhex('ce09f5f4000000000c729f9e8872b8bd00a06b0200000000007951') + bytes(29)


@dataclass(frozen=True)
class SubtitleSpec:
    file_id: int
    language_id: int
    row_count: int
    spans: int
    table_hash: str
    cue_hash: str


# Build 27243501. Each language_id is the high 32 bits of MurmurHash64A
# (seed 0) of the two-letter game key shown beside its public locale.
SUPPORTED = {
    'zh-CN': SubtitleSpec(  # cn
        0x0F4D232E1EA74C41, 0x5942CCF7, 7160, 23,
        '08d0ced9ead91e00966ff4ad22acbb56f1cdc6565f747675daf459ec60397549',
        '9a43f076c15ecdc573c8c36e5fd3a5207ba72928efdecd0ed0e27945eeeda887',
    ),
    'en-US': SubtitleSpec(  # us
        0x1C978E745545D8AE, 0x03F97B57, 7465, 22,
        '35cf91a4361468f04d4ea621d410f18d273c82e8ab134eaeae7eecefbb7d705d',
        '91e3f58121e3afdcaf0245f496e34025b7cdeb403eb70ae500c031bdbe8ab25a',
    ),
    'zh-TW': SubtitleSpec(  # tc
        0x0603A65953E81B5A, 0x9EBA952A, 7181, 23,
        'ef6266c8fadf8413e155cb70d7d87ab6dd9c3366cf6072f5518ce75d5516a1da',
        '16309f571499d735af4ccc1dfd26da1ed1e64607bad24bb8ff54bd5f56467b29',
    ),
    'en-GB': SubtitleSpec(  # gb
        0x74C0CFD909201BF7, 0x6F4515CB, 7507, 20,
        'c9cb5eda2306ddb1e8cc0e94677fbf2349fa923deb1c8caad79f6729fbb495c3',
        '584d4654a5835aedee4080ffab52ab7e633f134fcca269748ac5d30e848cd1c9',
    ),
    'fr-FR': SubtitleSpec(  # fr
        0x81D0E1F8A3D8887A, 0xFEA0F61F, 7188, 21,
        'b95b5ef6b8a7f57a52e430e10e2d1a4a4f53b80f57a0520b7bd5d19f83b8aeb6',
        '591dc630fc4c1eb470164716c26f087aa9eaaf8fac71cb9cbb5d51a6ffe02ad9',
    ),
    'it-IT': SubtitleSpec(  # it
        0xEE9A3247CA3509E0, 0xE2FB1ACD, 7184, 18,
        '91f5abf8d2fb314318802bc4eceff46108278ba8481684f3bd6889d0dfb9d2b1',
        '276002b2fa0eaf81ad6f81ad8ec7ac22891732b13f4f031df984d5342eb20ff1',
    ),
    'de-DE': SubtitleSpec(  # de
        0x71BF1225053C786A, 0xBA39C3EC, 7188, 24,
        'c6c57cde9b85cfb1ee244eafebf86a9a7bea068316d767223536a583f8dde1ab',
        '1b255a43cdfd624ce15188b615d27e3ffd31684e732b6b849e9045ad2a272534',
    ),
    'es-ES': SubtitleSpec(  # es
        0x4433547AD1883346, 0x31806842, 7184, 17,
        'c489530577c8d02926e71d8ed4e13afa3a2afb34fbdd64ea709f6aa3cf9f5cd4',
        'f0eac9760266c8efd7c485584445b02c1ad4a3688041af3f28e69bbab9b8aefa',
    ),
    'es-419': SubtitleSpec(  # ms
        0x8F70F696B046349A, 0xE5C65A36, 7184, 20,
        '719a6114a930f60102eb3d91a8018d3b4b695c9f0cc9bce7abd4c6d0ee34f5da',
        '1bdefb7f032bb78b8bd540e8a8fc261be756605d4d4bf852b948550087aec35c',
    ),
    'pt-PT': SubtitleSpec(  # pt
        0x2B0286662E27738C, 0x4A2CA9C9, 7181, 22,
        '510039cdebee644a7e35a37092021ba553ce25221b20a4eda41bf89f568e3624',
        'fa9219e7038e878c32cb00d88e061b50e3da740f9a62573f5e1afd904eae9d15',
    ),
    'pt-BR': SubtitleSpec(  # bp
        0x45DE54DDE958BB4E, 0x6EF58DEF, 7184, 28,
        'ddb66774961fd526bb625e219c071ac23b0af707ce3f75b7279af05d604703ca',
        'd18b071c7ca291e949fd680a18c03ce3ce4c025940f457495930486e404bc68b',
    ),
    'ja-JP': SubtitleSpec(  # jp
        0xE292A8332AFDFC61, 0x90B6AF29, 7188, 27,
        'b7b42dcab5e423d8b9cfb40e443dc18af7d8a9cf2461b0dda7455ad12f09cc53',
        '76f0cbbb83a77941cc458aae6282552cf548923e557317313ed5e575e6bea1d8',
    ),
    'ko-KR': SubtitleSpec(  # ko
        0xC720E98C3DBB76B4, 0xBBD7B5D1, 7231, 23,
        'd6b294a706a4ff7c603cf076dfa26df6c413340e7c8d2dbe1fdbfdce97a31f2b',
        'de185907b93fdefb03ebc30a7bc884a3b0eed26506db23cc755619a609942353',
    ),
    'pl-PL': SubtitleSpec(  # pl
        0x2424B67E8E29634C, 0x0F8857AA, 7181, 22,
        'b9709f83e8d12f8f38e36450c85c3b841f2152a6334001cec8e1ce0e154830ec',
        '92fed36a308bd11747ad5c4f1cb86b848751d524d7498850caf269cbc7188bb8',
    ),
    'ru-RU': SubtitleSpec(  # ru
        0x429F0AEB683CDA41, 0xC5BB18ED, 7179, 22,
        '87791fcf2d4cd3d1eecf1fa9b4283bf117778dd79d663be70f1aeab1e18d8add',
        '10fd2a366040c7bd4c0a4b5b7afc032aeea3d178d94211084d211b5ea82015d9',
    ),
}


class ArchiveEntry(NamedTuple):
    file_id: int
    type_id: int
    offset: int
    size: int
    stream_size: int
    gpu_size: int


class SubtitleError(ValueError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


@contextmanager
def classify(code):
    """Attach a stable failure code at the boundary that knows the operation."""
    try:
        yield
    except SubtitleError:
        raise
    except (OSError, ValueError, struct.error, IndexError, OverflowError) as exc:
        raise SubtitleError(code, str(exc)) from exc


def same_bytes(data, expected_hash):
    return hashlib.sha256(data).hexdigest() == expected_hash


def require_unlinked(path, info):
    if stat.S_ISLNK(info.st_mode) or getattr(info, 'st_file_attributes', 0) & 0x400:
        raise ValueError(f'Link or reparse point is not allowed: {path}')


def require_file(path):
    info = path.lstat()
    require_unlinked(path, info)
    if not stat.S_ISREG(info.st_mode):
        raise ValueError(f'Expected a regular file: {path}')


def directory_path(path, *, new=False):
    path = Path(path)
    if '..' in path.parts:
        raise ValueError(f'Parent traversal is not allowed: {path}')
    path = Path(os.path.abspath(path))
    if os.name == 'nt' and len(path.drive) != 2:
        raise ValueError(f'Use a local drive path: {path}')
    for part in (*reversed(path.parents), path):
        try:
            info = part.lstat()
        except FileNotFoundError:
            if not new:
                raise
            continue
        require_unlinked(part, info)
        if not stat.S_ISDIR(info.st_mode):
            raise ValueError(f'Expected a directory: {part}')
        if new and part == path:
            raise ValueError(f'Output directory already exists: {path}')
    return path


def require_outside_game(output, game):
    for part in (output, *output.parents):
        try:
            if part.samefile(game):
                raise ValueError(f'Output directory must be outside the game: {output}')
        except FileNotFoundError:
            continue


def read_toc(read_at, length):
    header = read_at(0, HEADER_SIZE)
    if len(header) != HEADER_SIZE:
        raise ValueError('Archive header is truncated')
    magic, type_count, file_count = struct.unpack_from('<3I', header)
    if magic != ARCHIVE_MAGIC or type_count > file_count:
        raise ValueError('Unsupported archive header')
    files_offset = HEADER_SIZE + type_count * TYPE_ROW.size
    toc_size = files_offset + file_count * FILE_ROW.size
    if toc_size > min(length, 16 * 1024 * 1024):
        raise ValueError('Archive table of contents exceeds its bounds')
    toc = read_at(HEADER_SIZE, toc_size - HEADER_SIZE)
    if len(toc) != toc_size - HEADER_SIZE:
        raise ValueError('Archive table of contents is truncated')
    type_rows = TYPE_ROW.iter_unpack(toc[:files_offset - HEADER_SIZE])
    declared = {row[2]: row[3] for row in type_rows}
    files = [
        ArchiveEntry(row[0], row[1], row[2], row[7], row[8], row[9])
        for row in FILE_ROW.iter_unpack(toc[files_offset - HEADER_SIZE:])
    ]
    if len(declared) != type_count or Counter(entry.type_id for entry in files) != declared:
        raise ValueError('Archive type counts do not match its file rows')
    return files


class BundleArchive:
    """Read slices only from the indexed ranges of the verified vanilla archive."""

    def __init__(self, data_dir):
        self.data_dir = data_dir
        self.reader = SimpleNamespace(**runpy.run_path(str(Path(__file__).with_name('extract-vanilla.py'))))
        self.chunks = {}
        index_path = data_dir / 'bundles.nxa'
        with classify('GAME_DATA'):
            require_file(index_path)
            raw_index = index_path.read_bytes()
        if not same_bytes(raw_index, INDEX_HASH):
            raise SubtitleError('INDEX_CHANGED',
                                f'Unsupported game build: bundles.nxa does not match Steam build {BUILD}')
        index_file = io.BytesIO(raw_index)
        index = b''.join(self.unpack_chunk(index_file, i)
                         for i in range(self.reader._chunk_count(index_file)))
        package = self.reader.BundleIndex(str(data_dir))
        count = U32.unpack_from(index, self.reader.PACKAGE_COUNT_OFFSET)[0]
        if self.reader.PACKAGE_TABLE_OFFSET + count * self.reader.PACKAGE_RECORD_SIZE > len(index):
            raise ValueError('Bundle package index is truncated')
        for i in range(count):
            at = self.reader.PACKAGE_TABLE_OFFSET + i * self.reader.PACKAGE_RECORD_SIZE
            if self.reader._package_name(index, at) == ARCHIVE:
                package._add_package(index, i)
        self.length = package.sizes.get(ARCHIVE, 0)
        self.parts = package.packages.get(ARCHIVE, [])
        self.starts = [part[2] for part in self.parts]
        if not self.parts or self.starts[0] != 0 or self.starts != sorted(set(self.starts)):
            raise ValueError('Cannot locate a consistent vanilla subtitle archive')

    def unpack_chunk(self, stream, chunk):
        offset, length, compressed, method, _ = self.reader._read_chunk_header(stream, chunk)
        if method not in (self.reader.UNCOMPRESSED, self.reader.COMPRESSED):
            raise ValueError('Unsupported bundle compression method')
        if offset + compressed > stream.seek(0, os.SEEK_END):
            raise ValueError('Bundle chunk exceeds its bounds')
        if method == self.reader.UNCOMPRESSED and compressed != length:
            raise ValueError('Bundle chunk length is inconsistent')
        # The optional native decoder has its own exception type.
        decode_error = getattr(self.reader.lz4_block, 'LZ4BlockError', ValueError)
        try:
            data = self.reader._chunk_payload(stream, offset, compressed, method, length)
        except (decode_error, IndexError) as exc:
            raise ValueError(f'Invalid bundle chunk: {exc}') from exc
        if len(data) != length:
            raise ValueError('Bundle chunk length is inconsistent')
        return data

    def bundle_chunks(self, number):
        if number not in self.chunks:
            path = self.data_dir / f'bundles.{number:02d}.nxa'
            require_file(path)
            with path.open('rb') as stream:
                count = self.reader._chunk_count(stream)
                if (count + 1) * self.reader.CHUNK_HEADER_SIZE > os.fstat(stream.fileno()).st_size:
                    raise ValueError('Bundle chunk index is truncated')
            offsets = self.reader._chunk_offsets(path)
            if not offsets or len(offsets) != count:
                raise ValueError(f'Cannot read bundle index: {path}')
            self.chunks[number] = path, sorted(offsets), offsets
        return self.chunks[number]

    def read_at(self, offset, count):
        end = offset + count
        if not 0 <= offset <= end <= self.length:
            raise ValueError('Requested slice is outside the vanilla archive')
        data = bytearray()
        while offset < end:
            i = bisect_right(self.starts, offset) - 1
            number, start, part_offset = self.parts[i]
            part_end = self.starts[i + 1] if i + 1 < len(self.parts) else self.length
            bundle_offset = start + offset - part_offset
            path, starts, chunks = self.bundle_chunks(number)
            chunk_index = bisect_right(starts, bundle_offset) - 1
            if chunk_index < 0:
                raise ValueError('Subtitle archive points before its bundle data')
            chunk_start = starts[chunk_index]
            with path.open('rb') as stream:
                raw = self.unpack_chunk(stream, chunks[chunk_start])
            pos = bundle_offset - chunk_start
            take = min(end - offset, part_end - offset, len(raw) - pos)
            if take <= 0:
                raise ValueError('Subtitle archive points outside its bundle chunk')
            data.extend(raw[pos:pos + take])
            offset += take
        return bytes(data)


def check_installed_patches(data_dir, spec):
    for path in sorted(data_dir.iterdir()):
        if not MAIN_PATCH.fullmatch(path.name):
            continue
        try:
            require_file(path)
            with path.open('rb') as stream:
                def read_at(offset, count):
                    stream.seek(offset)
                    return stream.read(count)

                files = read_toc(read_at, os.fstat(stream.fileno()).st_size)
        except (OSError, ValueError, struct.error) as exc:
            raise SubtitleError('PATCH_INVALID', f'Cannot verify installed patch {path.name}: {exc}') from exc
        if any((entry.file_id, entry.type_id) == (spec.file_id, STRINGS_TYPE) for entry in files):
            raise SubtitleError('CONFLICT',
                                f'Installed patch already changes the selected subtitle table: {path.name}')


def read_offsets(payload, spec):
    if len(payload) < 16:
        raise ValueError('Subtitle table header is truncated')
    header = struct.unpack_from('<4I', payload)
    if header != (STRINGS_MAGIC, 1, spec.row_count, spec.language_id):
        raise ValueError('Subtitle table layout or language does not match the selected build')
    pool_start = 16 + 8 * spec.row_count
    if pool_start > len(payload):
        raise ValueError('Subtitle table index is truncated')
    ids = struct.unpack_from(f'<{spec.row_count}I', payload, 16)
    if ids != tuple(sorted(set(ids))):
        raise ValueError('Subtitle table IDs are not strictly ordered')
    offsets = dict(zip(ids, struct.unpack_from(f'<{spec.row_count}I', payload, 16 + 4 * spec.row_count)))
    for offset in offsets.values():
        if not pool_start <= offset < len(payload):
            raise ValueError('Subtitle row offset is outside the string pool')
    return offsets


def read_rows(payload, offsets, *, muted=False):
    rows = {}
    for row_id, offset in offsets.items():
        end = payload.find(b'\0', offset)
        if end < 0:
            raise ValueError('Subtitle row is not NUL-terminated')
        if end == offset and not (muted and row_id == CUE_ID):
            raise ValueError(f'Unexpected empty subtitle row 0x{row_id:08X}')
        rows[row_id] = payload[offset:end]
    return rows


def mute_cue(payload, spec):
    # For an unknown table, inspect only its bounded directory and target row.
    # The cue fingerprint can refine the diagnosis, never authorize generation.
    offsets = read_offsets(payload, spec)
    at = offsets.get(CUE_ID)
    if at is None:
        raise SubtitleError('CUE_CHANGED', 'Recruitment subtitle cue is missing from the selected table')
    end = payload.find(b'\0', at)
    if end < 0:
        raise ValueError('Subtitle row is not NUL-terminated')
    if not same_bytes(memoryview(payload)[at:end], spec.cue_hash):
        raise SubtitleError('CUE_CHANGED', 'Recruitment subtitle cue does not match the selected build')
    if not same_bytes(payload, spec.table_hash):
        raise ValueError('Subtitle table does not match the selected build fingerprint')
    rows = read_rows(payload, offsets)
    cue = rows[CUE_ID]
    # Some original timelines overlap or run out of order. Verify the exact
    # cue above and count complete markers without imposing a new ordering.
    if not (TIMING.match(cue) and len(TIMING.findall(cue)) == spec.spans
            == cue.count(b'{') == cue.count(b'->') == cue.count(b'}')):
        raise SubtitleError('CUE_CHANGED', 'Recruitment subtitle timeline does not match the selected build')
    result = bytearray(payload)
    # The game can render unattached timecodes as literal text. Clear the entire
    # cue, keeping the byte span, original terminator, and every offset.
    result[at:at + len(cue)] = bytes(len(cue))
    result = bytes(result)
    checked_offsets = read_offsets(result, spec)
    checked_rows = read_rows(result, checked_offsets, muted=True)
    rows[CUE_ID] = b''
    if checked_offsets != offsets or checked_rows != rows:
        raise ValueError('Removing the recruitment cue would change another subtitle row')
    return result


def build_patch(spec, payload):
    header = struct.pack('<4I', ARCHIVE_MAGIC, 1, 1, 0) + PATCH_HEADER_TAIL
    type_row = TYPE_ROW.pack(0, 0, STRINGS_TYPE, 1, 0, 16, 64)
    offset = len(header) + len(type_row) + FILE_ROW.size + 8
    file_row = FILE_ROW.pack(spec.file_id, STRINGS_TYPE, offset, 0, 0, 0, 0, len(payload), 0, 0, 16, 64, 0)
    patch = header + type_row + file_row + bytes(8) + payload
    patch += bytes(max(256, (len(patch) + 15) & ~15) - len(patch))
    if read_toc(lambda at, size: patch[at:at + size], len(patch)) != [
        ArchiveEntry(spec.file_id, STRINGS_TYPE, offset, len(payload), 0, 0)
    ]:
        raise ValueError('Generated patch does not contain exactly the selected subtitle table')
    return patch


def prepare_patch(data_dir, spec):
    with classify('GAME_DATA'):
        check_installed_patches(data_dir, spec)
    with classify('ARCHIVE_INVALID'):
        archive = BundleArchive(data_dir)
        entries = [entry for entry in read_toc(archive.read_at, archive.length)
                   if (entry.file_id, entry.type_id) == (spec.file_id, STRINGS_TYPE)]
        if len(entries) != 1 or entries[0].stream_size or entries[0].gpu_size:
            raise SubtitleError('TABLE_MISSING',
                                'Cannot locate exactly one text-only subtitle resource in the vanilla archive')
        entry = entries[0]
        payload = archive.read_at(entry.offset, entry.size)
    with classify('TABLE_CHANGED'):
        muted = mute_cue(payload, spec)
    with classify('PATCH_INVALID'):
        return build_patch(spec, muted)


def write_patch(output, game, patch):
    output = directory_path(output, new=True)
    require_outside_game(output, game)
    output.mkdir(parents=True)
    target = output / PATCH_NAME
    pending = output / (PATCH_NAME + '.partial')
    staged = False
    try:
        require_outside_game(directory_path(output), game)
        with pending.open('xb') as stream:
            staged = True
            if stream.write(patch) != len(patch):
                raise OSError('Short write while saving the subtitle patch')
        require_outside_game(directory_path(output), game)
        # Both operations publish a complete file and refuse an existing target.
        if os.name == 'nt':
            pending.rename(target)
        else:
            os.link(pending, target)
            pending.unlink()
    except OSError:
        require_outside_game(directory_path(output), game)
        if staged:
            pending.unlink(missing_ok=True)
        try:
            output.rmdir()
        except OSError:
            pass
        raise


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--game-dir', required=True, type=Path, help='Helldivers 2 installation root')
    parser.add_argument('--language', required=True, choices=SUPPORTED)
    parser.add_argument('--out-dir', type=Path, help='new directory outside the game installation')
    parser.add_argument('--check-only', action='store_true', help='validate version and conflicts without writing')
    parser.add_argument('--diagnose', action='store_true', help='print one path-free diagnostic record without writing')
    args = parser.parse_args(argv)
    read_only = args.check_only or args.diagnose
    if not read_only and args.out_dir is None:
        parser.error('--out-dir is required unless --check-only or --diagnose is used')
    code = 'OK'
    try:
        with classify('GAME_DATA'):
            game = directory_path(args.game_dir)
            data = directory_path(game / 'data')
        if args.out_dir is not None:
            with classify('OUTPUT_ERROR'):
                require_outside_game(directory_path(args.out_dir, new=True), game)
        patch = prepare_patch(data, SUPPORTED[args.language])
        if not read_only:
            with classify('OUTPUT_ERROR'):
                write_patch(args.out_dir, game, patch)
    except SubtitleError as exc:
        code = exc.code
        if not args.diagnose:
            print(f'ERROR: [{code}] {exc}', file=sys.stderr)
    if args.diagnose:
        print(f'HD2_SUBTITLE_DIAG|{code}|{args.language}')
    elif code == 'OK':
        status = 'CHECKED' if args.check_only else 'OK'
        print(f'HD2_INTRO_SUBTITLES|{status}|{args.language}|{PATCH_NAME}')
    return 0 if code == 'OK' else 1


if __name__ == '__main__':
    sys.exit(main())
