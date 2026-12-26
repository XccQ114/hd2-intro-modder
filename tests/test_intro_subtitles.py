# SPDX-License-Identifier: CC-BY-NC-4.0
"""Regression tests for the opt-in text-only recruitment subtitle patch."""

from dataclasses import replace
import hashlib
import importlib.util
import os
from pathlib import Path
import struct
import sys

import pytest


script = Path(__file__).resolve().parents[1] / 'tools' / 'intro-subtitles.py'
loader = importlib.util.spec_from_file_location('intro_subtitles', script)
intro = importlib.util.module_from_spec(loader)
sys.modules[loader.name] = intro
loader.loader.exec_module(intro)

verifier_path = Path(__file__).with_name('verify_intro_languages.py')
verifier_loader = importlib.util.spec_from_file_location('verify_intro_languages', verifier_path)
verifier = importlib.util.module_from_spec(verifier_loader)
verifier_loader.loader.exec_module(verifier)


def test_supported_locales_match_independent_archive_inventory():
    assert len(verifier.EXPECTED) == 15
    assert {code: (s.file_id, s.language_id, s.row_count, s.spans)
            for code, s in intro.SUPPORTED.items()} == verifier.EXPECTED
    for field in ('file_id', 'language_id', 'table_hash', 'cue_hash'):
        assert len({getattr(s, field) for s in intro.SUPPORTED.values()}) == 15


def checksum(data):
    return hashlib.sha256(data).hexdigest()


def make_dsar(parts):
    header = bytearray(32)
    header[:4] = b'DSAR'
    struct.pack_into('<I', header, 8, len(parts))
    offset = 0
    count = 32 + 32 * len(parts)
    for part in parts:
        header += struct.pack('<QQIIBB6x', offset, count, len(part), len(part), 0, 2)
        offset += len(part)
        count += len(part)
    return bytes(header) + b''.join(parts)


def make_index(archive):
    bundle_index = bytearray(0x50)
    struct.pack_into('<I', bundle_index, 0x10, 1)
    struct.pack_into('<QIII', bundle_index, 0x18, len(archive), 0x50, 2, 0x30)
    struct.pack_into('<QI3xB', bundle_index, 0x30, 0, 0, 0)
    struct.pack_into('<QI3xB', bundle_index, 0x40, 135, 0, 1)
    return make_dsar([bundle_index + intro.ARCHIVE.encode('ascii') + b'\0'])


def make_table(lang, cue, *, alias=False):
    other = b'untouched menu and mission subtitle'
    pool_offset = 16 + 32
    cue_offset = pool_offset + len(other) + 1
    # The short recruitment row follows the cue in the pool, but precedes it by ID.
    offsets = (pool_offset, cue_offset if alias else pool_offset, cue_offset + len(cue) + 1, cue_offset)
    return (struct.pack('<12I', 0x3E85F3AE, 1, 4, lang, 0x12, 0x21, 0xB5B289FE, 0xE7E443A0, *offsets)
            + other + b'\0' + cue + b'\0untouched short recruitment row\0')


@pytest.fixture(params=['zh-CN', 'en-US'])
def installed_game(request, tmp_path, monkeypatch):
    lang = request.param
    game = tmp_path / 'game'
    data = game / 'data'
    data.mkdir(parents=True)
    baseline = intro.SUPPORTED[lang]
    # Deliberately exercise overlapping and out-of-order markers, as in the original tables.
    cue = ''.join(f'{{{i}.03->{i + 2}.00}}{lang} 字幕。'
                  for i in reversed(range(baseline.spans))).encode('utf-8')
    table = make_table(baseline.language_id, cue)
    spec = replace(baseline, row_count=4, table_hash=checksum(table), cue_hash=checksum(cue))
    monkeypatch.setitem(intro.SUPPORTED, lang, spec)
    archive = intro.build_patch(spec, table)
    index = make_index(archive)
    monkeypatch.setattr(intro, 'INDEX_HASH', checksum(index))
    (data / 'bundles.nxa').write_bytes(index)
    (data / 'bundles.00.nxa').write_bytes(make_dsar([archive[:51], archive[51:135]]))
    (data / 'bundles.01.nxa').write_bytes(make_dsar([archive[135:219], archive[219:]]))
    return game, lang, spec, table, cue


def run(installed_game, *arguments):
    game, lang, *_ = installed_game
    return intro.main(['--game-dir', str(game), '--language', lang, *map(str, arguments)])


def assert_diagnosis(installed_game, capsys, code, *arguments):
    game, lang, *_ = installed_game

    def snapshot():
        return {p: p.read_bytes() if p.is_file() else None for p in game.parent.rglob('*')}

    before = snapshot()
    assert run(installed_game, '--diagnose', *arguments) == (0 if code == 'OK' else 1)
    response = capsys.readouterr()
    assert response.out == f'HD2_SUBTITLE_DIAG|{code}|{lang}\n'
    assert response.out.isascii() and response.err == ''
    assert snapshot() == before


@pytest.mark.parametrize('installed_game', verifier.EXPECTED, indirect=True)
def test_diagnose_validates_without_writing(installed_game, tmp_path, capsys):
    assert_diagnosis(installed_game, capsys, 'OK')
    assert_diagnosis(installed_game, capsys, 'OK', '--out-dir', tmp_path / '私有路径' / 'out')


def assert_rejected(installed_game, code, tmp_path, capsys):
    assert_diagnosis(installed_game, capsys, code)
    out = tmp_path / 'no output'
    for arguments in [('--check-only',), ('--out-dir', out)]:
        assert run(installed_game, *arguments) == 1
        response = capsys.readouterr()
        assert response.out == '' and response.err.startswith(f'ERROR: [{code}] ')
        assert not out.exists()


@pytest.mark.parametrize('damage,code', [
    ('missing index', 'GAME_DATA'),
    ('missing bundle', 'ARCHIVE_INVALID'),
    ('truncated bundle', 'ARCHIVE_INVALID'),
    ('bad chunk count', 'ARCHIVE_INVALID'),
    ('bad compression', 'ARCHIVE_INVALID'),
    ('bad offset', 'ARCHIVE_INVALID'),
    ('truncated lz4', 'ARCHIVE_INVALID'),
])
def test_damaged_bundles(installed_game, damage, code, tmp_path, capsys):
    game, *_ = installed_game
    data = game / 'data'
    first = data / 'bundles.00.nxa'
    second = data / 'bundles.01.nxa'
    if damage == 'missing index':
        (data / 'bundles.nxa').unlink()
    elif damage == 'missing bundle':
        second.unlink()
    elif damage == 'truncated bundle':
        second.write_bytes(second.read_bytes()[:-1])
    elif damage == 'bad chunk count':
        first.write_bytes(b'DSAR' + bytes(4) + b'\xff' * 4)
    else:
        raw = bytearray(first.read_bytes())
        if damage == 'bad compression':
            raw[32 + 24] = 255
        elif damage == 'bad offset':
            struct.pack_into('<Q', raw, 32 + 8, 2**64 - 1)
        else:
            raw[32 + 24] = 3
            struct.pack_into('<I', raw, 32 + 20, 1)
            raw[96] = 0xf0  # missing LZ4 literal-length extension
        first.write_bytes(raw)
    assert_rejected(installed_game, code, tmp_path, capsys)


@pytest.mark.parametrize('damage,code', [
    ('bad toc', 'ARCHIVE_INVALID'),
    ('missing table', 'TABLE_MISSING'),
    ('bad table header', 'TABLE_CHANGED'),
    ('bad row offset', 'TABLE_CHANGED'),
    ('unterminated row', 'TABLE_CHANGED'),
    ('other row', 'TABLE_CHANGED'),
    ('missing cue', 'CUE_CHANGED'),
    ('empty cue', 'CUE_CHANGED'),
    ('changed cue', 'CUE_CHANGED'),
])
def test_changed_archive_with_matching_index(installed_game, damage, code, tmp_path, capsys):
    game, _, spec, table, cue = installed_game
    archive = bytearray(intro.build_patch(spec, table))
    if damage == 'bad toc':
        archive[0] ^= 1
    elif damage == 'missing table':
        archive[104] ^= 1
    elif damage == 'bad table header':
        archive[192] ^= 1
    elif damage == 'bad row offset':
        struct.pack_into('<I', archive, 192 + 44, 2**32 - 1)
    elif damage == 'unterminated row':
        end = archive.index(cue) + len(cue)
        archive[end:192 + len(table)] = b'x' * (192 + len(table) - end)
    elif damage == 'other row':
        archive[archive.index(b'untouched')] ^= 1
    elif damage == 'missing cue':
        archive[192 + 28] ^= 1
    elif damage == 'empty cue':
        archive[archive.index(cue)] = 0
    elif damage == 'changed cue':
        archive[archive.index(cue) + len(cue) - 1] ^= 1
    (game / 'data' / 'bundles.00.nxa').write_bytes(make_dsar([archive[:51], archive[51:135]]))
    (game / 'data' / 'bundles.01.nxa').write_bytes(make_dsar([archive[135:219], archive[219:]]))
    assert_rejected(installed_game, code, tmp_path, capsys)


def test_diagnose_includes_final_patch_validation(installed_game, tmp_path, monkeypatch, capsys):
    def reject_patch(spec, payload):
        raise ValueError('Final patch validation failed')

    monkeypatch.setattr(intro, 'build_patch', reject_patch)
    assert_rejected(installed_game, 'PATCH_INVALID', tmp_path, capsys)


def only_patch_row(patch):
    assert struct.unpack_from('<4I', patch) == (0xF0000011, 1, 1, 0)
    assert struct.unpack_from('<IIQIIII', patch, 72) == (0, 0, 0x0D972BAB10B40FD3, 1, 0, 16, 64)
    fid, tid, at, stream, gpu, buffer_at, gpu_buffer, size, stream_size, gpu_size, align, gpu_align, index = (
        struct.unpack_from('<7Q6I', patch, 104)
    )
    assert (tid, at, stream, gpu, buffer_at, gpu_buffer) == (0x0D972BAB10B40FD3, 192, 0, 0, 0, 0)
    assert (stream_size, gpu_size, align, gpu_align, index) == (0, 0, 16, 64, 0)
    assert len(patch) >= max(256, at + size) and len(patch) % 16 == 0
    return fid, patch[at:at + size]


@pytest.mark.parametrize('installed_game', verifier.EXPECTED, indirect=True)
def test_generates_only_the_selected_table_and_preserves_every_other_byte(installed_game, tmp_path, capsys):
    game, lang, spec, original_table, cue = installed_game
    # Generation itself can create a previously absent output parent.
    out = tmp_path / 'out' / 'selected language'
    game_before = {p: p.read_bytes() for p in (game / 'data').iterdir()}
    assert run(installed_game, '--out-dir', out) == 0
    assert capsys.readouterr().out.strip() == f'HD2_INTRO_SUBTITLES|OK|{lang}|9ba626afa44a3aa3.patch_1'
    target = out / '9ba626afa44a3aa3.patch_1'
    assert list(out.iterdir()) == [target]
    original_patch = target.read_bytes()
    fid, muted_table = only_patch_row(original_patch)
    assert fid == spec.file_id
    cue_offset = original_table.index(cue)
    assert muted_table[:cue_offset] == original_table[:cue_offset]
    assert muted_table[cue_offset + len(cue):] == original_table[cue_offset + len(cue):]
    assert muted_table[cue_offset:cue_offset + len(cue)] == bytes(len(cue))
    assert {p: p.read_bytes() for p in (game / 'data').iterdir()} == game_before

    assert run(installed_game, '--out-dir', out) == 1
    assert 'already exists' in capsys.readouterr().err
    assert target.read_bytes() == original_patch


def test_check_only_leaves_no_output(installed_game, tmp_path, capsys):
    _, lang, *_ = installed_game
    out = tmp_path / 'no output'
    assert run(installed_game, '--check-only', '--out-dir', out) == 0
    assert capsys.readouterr().out.startswith(f'HD2_INTRO_SUBTITLES|CHECKED|{lang}|')
    assert not out.exists()


def test_unknown_build_fails_before_writing(installed_game, tmp_path, capsys):
    game, *_ = installed_game
    index = game / 'data' / 'bundles.nxa'
    index.write_bytes(index.read_bytes() + b'wrong version')
    assert_diagnosis(installed_game, capsys, 'INDEX_CHANGED')
    out = tmp_path / 'no output'
    assert run(installed_game, '--out-dir', out) == 1
    assert 'Unsupported game build' in capsys.readouterr().err
    assert not out.exists()


def test_changed_table_fails_despite_matching_bundle_index(installed_game, monkeypatch, tmp_path, capsys):
    _, lang, spec, *_ = installed_game
    monkeypatch.setitem(intro.SUPPORTED, lang, replace(spec, table_hash='0' * 64))
    out = tmp_path / 'no output'
    assert run(installed_game, '--out-dir', out) == 1
    assert 'table does not match' in capsys.readouterr().err
    assert not out.exists()


@pytest.mark.parametrize('kind,needle', [('same table', 'already changes'), ('bad TOC', 'Cannot verify installed patch')])
def test_installed_table_conflict_or_bad_toc_blocks_generation(installed_game, kind, needle, tmp_path, capsys):
    game, _, spec, table, _ = installed_game
    # Detect by resource ID and type, independent of archive file numbering or name.
    conflicting = game / 'data' / '1111222233334444.patch_17'
    payload = intro.build_patch(spec, table) if kind == 'same table' else b'bad TOC'
    conflicting.write_bytes(payload)
    assert_diagnosis(installed_game, capsys, 'CONFLICT' if kind == 'same table' else 'PATCH_INVALID')
    out = tmp_path / 'no output'
    assert run(installed_game, '--out-dir', out) == 1
    assert needle in capsys.readouterr().err
    assert not out.exists()
    assert conflicting.read_bytes() == payload


def test_unrelated_installed_patch_in_same_numbered_slot_is_allowed(installed_game, tmp_path):
    game, _, spec, table, _ = installed_game
    unrelated = game / 'data' / intro.PATCH_NAME
    unrelated.write_bytes(intro.build_patch(replace(spec, file_id=spec.file_id + 1), table))
    assert run(installed_game, '--out-dir', tmp_path / 'elsewhere') == 0


def test_output_inside_game_is_rejected(installed_game, capsys):
    game, *_ = installed_game
    out = game / 'nested' / 'out'
    assert_diagnosis(installed_game, capsys, 'OUTPUT_ERROR', '--out-dir', out)
    assert run(installed_game, '--out-dir', out) == 1
    assert 'outside the game' in capsys.readouterr().err
    assert not out.parent.exists()


def test_output_through_link_is_rejected(installed_game, tmp_path, capsys):
    real = tmp_path / 'real out'
    real.mkdir()
    link = tmp_path / 'linked out'
    try:
        link.symlink_to(real, target_is_directory=True)
    except OSError as exc:
        pytest.skip(f'cannot create a symlink in the test directory: {exc}')
    assert run(installed_game, '--out-dir', link / 'nested') == 1
    assert 'Link or reparse point' in capsys.readouterr().err
    assert list(real.iterdir()) == []


def test_publish_race_preserves_the_other_file(installed_game, tmp_path, monkeypatch, capsys):
    out = tmp_path / 'output'
    other = b'created concurrently'

    if os.name == 'nt':
        rename = Path.rename

        def create_before_rename(source, target):
            target.write_bytes(other)
            return rename(source, target)

        monkeypatch.setattr(Path, 'rename', create_before_rename)
    else:
        link = os.link

        def create_before_link(source, target):
            target.write_bytes(other)
            return link(source, target)

        monkeypatch.setattr(os, 'link', create_before_link)

    assert run(installed_game, '--out-dir', out) == 1
    assert capsys.readouterr().err.startswith('ERROR: [OUTPUT_ERROR] ')
    target = out / intro.PATCH_NAME
    assert list(out.iterdir()) == [target]
    assert target.read_bytes() == other


def test_shared_cue_offset_rejected(installed_game):
    _, _, spec, _, cue = installed_game
    shared_table = make_table(spec.language_id, cue, alias=True)
    with pytest.raises(ValueError, match='subtitle row'):
        intro.mute_cue(shared_table, replace(spec, table_hash=checksum(shared_table)))


@pytest.mark.parametrize('lang', ['en', 'en-UK', 'es', 'pt', 'zh', 'all'])
def test_ambiguous_or_unknown_locale_never_writes(lang, tmp_path):
    out = tmp_path / 'out'
    with pytest.raises(SystemExit) as exc:
        intro.main(['--game-dir', str(tmp_path), '--language', lang, '--out-dir', str(out)])
    assert exc.value.code == 2
    assert not out.exists()


@pytest.mark.parametrize('installed_game,other', [
    ('zh-TW', 'zh-CN'), ('en-GB', 'en-US'), ('es-419', 'es-ES'), ('pt-BR', 'pt-PT'),
], indirect=['installed_game'])
def test_other_region_cannot_substitute_for_selected_table(installed_game, other, tmp_path, capsys):
    game, _, spec, table, _ = installed_game
    out = tmp_path / 'wrong region'
    assert intro.main(['--game-dir', str(game), '--language', other, '--out-dir', str(out)]) == 1
    assert 'exactly one' in capsys.readouterr().err
    assert not out.exists()
    # Even with an otherwise matching fingerprint, the language in the header must agree.
    with pytest.raises(ValueError, match='language'):
        intro.mute_cue(table, replace(spec, language_id=intro.SUPPORTED[other].language_id))


def test_exact_cue_and_complete_timeline_required(installed_game):
    _, _, spec, table, cue = installed_game
    with pytest.raises(ValueError, match='cue'):
        intro.mute_cue(table, replace(spec, cue_hash='0' * 64))
    with pytest.raises(ValueError, match='timeline'):
        intro.mute_cue(table, replace(spec, spans=spec.spans + 1))
    for malformed in (b'prefix' + cue, cue + b'{', cue.replace(b'.03', b'.3', 1)):
        bad_table = make_table(spec.language_id, malformed)
        bad_spec = replace(spec, table_hash=checksum(bad_table), cue_hash=checksum(malformed))
        with pytest.raises(ValueError, match='timeline'):
            intro.mute_cue(bad_table, bad_spec)


@pytest.mark.parametrize('installed_game', ['es-419'], indirect=True)
def test_independent_acceptance_rejects_corruption_and_incomplete_coverage(
        installed_game, tmp_path, monkeypatch):
    game, code, spec, table, cue = installed_game
    root = tmp_path / 'patches'
    out = root / code
    assert run(installed_game, '--out-dir', out) == 0
    target = out / intro.PATCH_NAME
    patch = target.read_bytes()
    expected = (spec.file_id, spec.language_id, spec.row_count, spec.spans)
    monkeypatch.setattr(verifier, 'INDEX_SHA256', intro.INDEX_HASH)
    monkeypatch.setattr(verifier, 'ARCHIVE_SHA256', checksum(intro.build_patch(spec, table)))
    with pytest.raises(ValueError, match='directory per locale'):
        verifier.verify(game, root)
    monkeypatch.setattr(verifier, 'EXPECTED', {code: expected})
    report, = verifier.verify(game, root)['languages']
    assert report['target_bytes'] == len(cue)
    assert report['unchanged_rows'] == spec.row_count - 1
    assert report['patch_sha256'] == checksum(patch)

    start = 192 + table.index(cue)
    stop = start + len(cue)
    for offset in (8, 104, 168, 184, 192 + 12, start - 2, start, stop - 1, stop, stop + 1, -1):
        damaged = bytearray(patch)
        damaged[offset] ^= 1
        with pytest.raises(ValueError):
            verifier.verify_patch(code, table, damaged)
    alias = make_table(spec.language_id, cue, alias=True)
    aliased_patch = patch[:192] + alias[:start - 192] + patch[start:]
    with pytest.raises(ValueError, match='overlaps'):
        verifier.verify_patch(code, alias, aliased_patch)
    (out / (intro.PATCH_NAME + '.stream')).write_bytes(b'unexpected')
    with pytest.raises(ValueError, match='expected only'):
        verifier.verify(game, root)
