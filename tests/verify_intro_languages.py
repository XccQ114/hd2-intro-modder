# SPDX-License-Identifier: CC-BY-NC-4.0
"""Offline acceptance check for all 15 recruitment patches on Steam build 27243501.

Run with --game-dir GAME --patch-root DIR. DIR must contain one directory per
locale, each holding only 9ba626afa44a3aa3.patch_1. Nothing is extracted to disk.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import struct
import sys


ARCHIVE = '9ba626afa44a3aa3'
INDEX_SHA256 = 'ee2c47d056bb74657e0526cfbe77ba0e17be317ae76a35e832e1c9aa90f9cfa6'
ARCHIVE_SHA256 = '17d36f569a140f502856ddebb076bf7381b5c9ff53fb373f661a703075dccfe1'
STRINGS = 0x0D972BAB10B40FD3
TARGET = 0xE7E443A0

# Independent observations from the original archive, keyed by locale.
# Each tuple holds the file ID, language ID, row count and timeline marker count.
EXPECTED = {
    'zh-CN':  (0x0F4D232E1EA74C41, 0x5942CCF7, 7160, 23),
    'en-US':  (0x1C978E745545D8AE, 0x03F97B57, 7465, 22),
    'zh-TW':  (0x0603A65953E81B5A, 0x9EBA952A, 7181, 23),
    'en-GB':  (0x74C0CFD909201BF7, 0x6F4515CB, 7507, 20),
    'fr-FR':  (0x81D0E1F8A3D8887A, 0xFEA0F61F, 7188, 21),
    'it-IT':  (0xEE9A3247CA3509E0, 0xE2FB1ACD, 7184, 18),
    'de-DE':  (0x71BF1225053C786A, 0xBA39C3EC, 7188, 24),
    'es-ES':  (0x4433547AD1883346, 0x31806842, 7184, 17),
    'es-419': (0x8F70F696B046349A, 0xE5C65A36, 7184, 20),
    'pt-PT':  (0x2B0286662E27738C, 0x4A2CA9C9, 7181, 22),
    'pt-BR':  (0x45DE54DDE958BB4E, 0x6EF58DEF, 7184, 28),
    'ja-JP':  (0xE292A8332AFDFC61, 0x90B6AF29, 7188, 27),
    'ko-KR':  (0xC720E98C3DBB76B4, 0xBBD7B5D1, 7231, 23),
    'pl-PL':  (0x2424B67E8E29634C, 0x0F8857AA, 7181, 22),
    'ru-RU':  (0x429F0AEB683CDA41, 0xC5BB18ED, 7179, 22),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def original_tables(game):
    data = game / 'data'
    require(digest((data / 'bundles.nxa').read_bytes()) == INDEX_SHA256, 'Unexpected bundle index')
    extractor = Path(__file__).resolve().parents[1] / 'tools' / 'extract-vanilla.py'
    index = runpy.run_path(str(extractor))['BundleIndex'](str(data)).build()
    archive = index.reconstruct(ARCHIVE)
    require(archive and digest(archive) == ARCHIVE_SHA256, 'Unexpected original archive')

    # Enumerate the whole archive, including languages absent from EXPECTED.
    magic, types, files = struct.unpack_from('<3I', archive)
    require(magic == 0xF0000011, 'Bad archive header')
    found = {}
    for i in range(files):
        file_id, kind, at, size, stream, gpu = struct.unpack_from(
            '<3Q32x3I', archive, 72 + 32 * types + 80 * i)
        if kind != STRINGS:
            continue
        table = archive[at:at + size]
        magic, version, count = struct.unpack_from('<3I', table)
        require(len(table) == size and magic == 0x3E85F3AE, 'Bad original table')
        if not count:  # The archive includes a 12-byte empty table without a language ID.
            continue
        ids = struct.unpack_from(f'<{count}I', table, 16)
        if TARGET not in ids:
            continue
        require(version == 1 and stream == gpu == 0, 'Unexpected subtitle resource type')
        require(file_id not in found and len(set(ids)) == count, 'Duplicate table or row ID')
        found[file_id] = table
    require(len(found) == len(EXPECTED) and set(found) == {v[0] for v in EXPECTED.values()},
            'Original subtitle tables do not match the expected locale set')
    return found


def verify_patch(code, table, patch):
    file_id, language, count, markers = EXPECTED[code]
    require(struct.unpack_from('<4I', table) == (0x3E85F3AE, 1, count, language),
            f'{code} original language or row count mismatch')
    end = 192 + len(table)
    require(len(patch) == max(256, (end + 15) & ~15), f'{code} wrong patch length')
    require(struct.unpack_from('<4I', patch) == (0xF0000011, 1, 1, 0)
            and patch[16:72] == bytes.fromhex('ce09f5f4000000000c729f9e8872b8bd00a06b0200000000007951') + bytes(29)
            and struct.unpack_from('<IIQIIII', patch, 72) == (0, 0, STRINGS, 1, 0, 16, 64),
            f'{code} invalid single-table header')
    require(struct.unpack_from('<7Q6I', patch, 104)
            == (file_id, STRINGS, 192, 0, 0, 0, 0, len(table), 0, 0, 16, 64, 0),
            f'{code} wrong file ID or resource layout')
    require(not any(patch[184:192]) and not any(patch[end:]), f'{code} nonzero padding')

    ids = struct.unpack_from(f'<{count}I', table, 16)
    offsets = struct.unpack_from(f'<{count}I', table, 16 + 4 * count)
    start = offsets[ids.index(TARGET)]
    stop = table.index(b'\0', start)
    cue = table[start:stop]
    require(len(re.findall(rb'\{\d{1,2}\.\d\d->\d{1,2}\.\d\d\}', cue)) == markers,
            f'{code} wrong original timeline')
    changed = patch[192:end]
    require(changed[start:stop] == bytes(stop - start), f'{code} target is not entirely NUL')
    require(changed[:start] == table[:start] and changed[stop:] == table[stop:],
            f'{code} changed bytes outside target')

    # An overlapping offset could change another row even when the byte diff is exact.
    for row_id, offset in zip(ids, offsets):
        require(16 + 8 * count <= offset < len(table), f'{code} invalid row offset')
        terminator = table.index(b'\0', offset)
        if row_id != TARGET:
            require(terminator <= start or offset >= stop, f'{code} another row overlaps target')
    return dict(language=code, table_id=f'{file_id:016x}', language_id=f'{language:08x}',
                row_count=count, target_bytes=len(cue), unchanged_rows=count - 1,
                timeline_markers=markers, table_sha256=digest(table), target_sha256=digest(cue),
                patch_bytes=len(patch), patch_sha256=digest(patch))


def verify(game, root):
    require({p.name for p in root.iterdir() if p.is_dir()} == set(EXPECTED),
            'Expected one patch directory per locale')
    tables = original_tables(game)
    results = []
    for code, (file_id, *_) in EXPECTED.items():
        directory = root / code
        name = ARCHIVE + '.patch_1'
        require([p.name for p in directory.iterdir()] == [name], f'{code} expected only {name}')
        results.append(verify_patch(code, tables[file_id], (directory / name).read_bytes()))
    return dict(build='27243501', archive_sha256=ARCHIVE_SHA256, languages=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--game-dir', type=Path, required=True)
    parser.add_argument('--patch-root', type=Path, required=True)
    args = parser.parse_args()
    try:
        report = verify(args.game_dir, args.patch_root)
    except (OSError, ValueError, struct.error) as exc:
        print(f'ERROR: {exc}', file=sys.stderr)
        return 1
    print(json.dumps(report, indent=2))
    return 0


if __name__ == '__main__':
    sys.exit(main())
