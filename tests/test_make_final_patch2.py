# SPDX-License-Identifier: CC-BY-NC-4.0
"""Unit tests for src/make-final-patch2.py - the packaging core.

The real base container and notice video are multi-megabyte game files, so these tests
build tiny synthetic stand-ins. The packager copies the base blob, rewrites u32
values at ten fixed offsets, and streams three inputs with 16-byte alignment.
The video2 fixture includes the fields checked by the packager. Read, write and
verification failures must preserve any previous output pair.

The module is loaded by path because its filename contains dashes, so a normal
`import` statement cannot reach it. The `if __name__ == '__main__'` guard in the
module keeps main() from running at import time.
"""
import importlib.util
import os
import struct
import sys
from pathlib import Path

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
MODULE_PATH = os.path.join(ROOT, 'src', 'make-final-patch2.py')

_spec = importlib.util.spec_from_file_location('make_final_patch2', MODULE_PATH)
mfp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mfp)


# --------------------------------------------------------------------- helpers
BASE_SIZE = 0x0310      # covers the highest offset written (0x0308 + 4 bytes)
WEM_LEN = 1000
V1_LEN = 500
V2_LEN = 700
MIB = 1024 * 1024
PATCH_NAME = '9ba626afa44a3aa3.patch_0'


def make_wem(n=WEM_LEN):
    return b'RIFF' + struct.pack('<I', n - 8) + b'WAVE' + b'\x00' * (n - 12)


def make_bk2(n, fill):
    return b'KB2n' + bytes([fill]) * (n - 4)


def make_video2(n=V2_LEN, *, frames=1, flags=0x40012):
    data = bytearray(make_bk2(n, 0x0B))
    struct.pack_into('<I', data, 0x08, frames)
    struct.pack_into('<I', data, 0x24, flags)
    return bytes(data)


@pytest.fixture
def paths(tmp_path):
    """Synthetic base / notice / video / wem plus an (initially absent) output dir."""
    base = tmp_path / 'base.patch_0'
    base.write_bytes(bytes(BASE_SIZE))
    notice = tmp_path / 'notice.stream'
    notice.write_bytes(make_bk2(V1_LEN, 0x0A))
    video = tmp_path / 'video.bk2'
    video.write_bytes(make_video2())
    wem = tmp_path / 'audio.wem'
    wem.write_bytes(make_wem())
    return {
        'base': str(base),
        'v1': str(notice),
        'v2': str(video),
        'wem': str(wem),
        'out': str(tmp_path / 'out'),
    }


@pytest.fixture
def existing_outputs(paths):
    out = Path(paths['out'])
    out.mkdir()
    outputs = {out / PATCH_NAME: b'previous patch', out / (PATCH_NAME + '.stream'): b'previous stream'}
    for path, data in outputs.items():
        path.write_bytes(data)
    return outputs


def assert_outputs_preserved(outputs):
    out = next(iter(outputs)).parent
    assert set(out.iterdir()) == outputs.keys()
    for path, data in outputs.items():
        assert path.read_bytes() == data


def build_argv(paths, extra=None, with_wem=True):
    argv = ['make-final-patch2.py']
    if with_wem:
        argv += ['--wem', paths['wem']]
    argv += ['--v2', paths['v2'], '--v1', paths['v1'], '--base', paths['base'], '--out', paths['out']]
    if extra:
        argv += extra
    return argv


def run_ok(monkeypatch, paths, extra=None, with_wem=True):
    """Run main() in-process so coverage.py can observe it."""
    monkeypatch.setattr(sys, 'argv', build_argv(paths, extra, with_wem))
    mfp.main()


def run_exit(monkeypatch, paths, extra=None, with_wem=True):
    """Run main() expecting SystemExit; returns its exit code."""
    monkeypatch.setattr(sys, 'argv', build_argv(paths, extra, with_wem))
    with pytest.raises(SystemExit) as excinfo:
        mfp.main()
    return excinfo.value.code


# --------------------------------------------------------------------- pad16
@pytest.mark.parametrize('n,expected', [
    (0, 0), (1, 16), (15, 16), (16, 16), (17, 32), (31, 32), (32, 32), (1000, 1008),
])
def test_pad16_rounds_up_to_a_multiple_of_16(n, expected):
    assert mfp.pad16(n) == expected


# --------------------------------------------------------------------- happy path
@pytest.mark.parametrize('sizes', [(WEM_LEN, V1_LEN, V2_LEN), (4, 4, 0x50), (MIB + 13, MIB, 2 * MIB + 1)])
def test_stream_matches_original_layout_with_bounded_reads(monkeypatch, paths, sizes, existing_outputs):
    wav_len, v1_len, v2_len = sizes
    wem = b'RIFF' if wav_len == 4 else make_wem(wav_len)
    v1 = make_bk2(v1_len, 0x0A)
    v2 = make_video2(v2_len)
    for key, data in [('wem', wem), ('v1', v1), ('v2', v2)]:
        Path(paths[key]).write_bytes(data)

    reads = {}

    def track_reads(path, mode):
        file = open(path, mode)
        if mode == 'rb':
            read = file.read
            sizes_for_file = reads.setdefault(str(path), [])

            def tracked_read(size=-1):
                sizes_for_file.append(size)
                return read(size)

            file.read = tracked_read
        return file

    monkeypatch.setattr(mfp, 'open', track_reads, raising=False)
    run_ok(monkeypatch, paths)

    stream_path = Path(paths['out']) / (PATCH_NAME + '.stream')
    v1_off = (wav_len + 15) // 16 * 16
    v2_off = (v1_off + v1_len + 15) // 16 * 16
    expected = wem + bytes(v1_off - wav_len) + v1 + bytes(v2_off - v1_off - v1_len) + v2
    assert stream_path.read_bytes() == expected
    assert set(stream_path.parent.iterdir()) == existing_outputs.keys()
    for key in ('wem', 'v1', 'v2'):
        assert all(0 < size <= MIB for size in reads[paths[key]])
    assert [sizes for path, sizes in reads.items() if Path(path).name == stream_path.name] == [[4, 4, 0x50]]


def test_all_ten_container_fields_are_rewritten(monkeypatch, paths):
    run_ok(monkeypatch, paths)
    with open(os.path.join(paths['out'], '9ba626afa44a3aa3.patch_0'), 'rb') as f:
        patch = f.read()

    def u32(off):
        return struct.unpack_from('<I', patch, off)[0]

    v1_off = mfp.pad16(WEM_LEN)
    v2_off = mfp.pad16(v1_off + V1_LEN)

    assert u32(0x0104) == WEM_LEN, 'WAV size'
    assert u32(0x0308) == WEM_LEN, 'WAV size (copy)'
    for off in (0x0130, 0x0180, 0x01D0, 0x0220, 0x0270):
        assert u32(off) == v1_off, 'video1 offset ref at 0x%04X' % off
    assert u32(0x0294) == V1_LEN, 'video1 size'
    assert u32(0x02C0) == v2_off, 'video2 offset'
    assert u32(0x02E4) == V2_LEN, 'video2 size'


def test_container_length_is_preserved(monkeypatch, paths):
    run_ok(monkeypatch, paths)
    with open(os.path.join(paths['out'], '9ba626afa44a3aa3.patch_0'), 'rb') as f:
        patch = f.read()
    assert len(patch) == BASE_SIZE, 'only field values change, never the container length'


def test_num_option_selects_the_output_filenames(monkeypatch, paths):
    run_ok(monkeypatch, paths, ['--num', '3'])
    assert os.path.exists(os.path.join(paths['out'], '9ba626afa44a3aa3.patch_3'))
    assert os.path.exists(os.path.join(paths['out'], '9ba626afa44a3aa3.patch_3.stream'))


def test_output_directory_is_created_when_missing(monkeypatch, paths):
    assert not os.path.isdir(paths['out'])
    run_ok(monkeypatch, paths)
    assert os.path.isdir(paths['out'])


# --------------------------------------------------------------------- error paths
def test_omitting_wem_exits_1(monkeypatch, paths, capsys):
    assert run_exit(monkeypatch, paths, with_wem=False) == 1
    output = capsys.readouterr().out
    assert 'no wem audio provided' in output
    assert 'ffmpeg -i "source-video.mp4"' in output
    assert '-c:a pcm_s16le -ar 48000 -ac 2' in output


def test_missing_wem_file_exits_1(monkeypatch, paths):
    paths['wem'] = os.path.join(paths['out'], 'nope.wem')
    assert run_exit(monkeypatch, paths) == 1


def test_missing_video_exits_1(monkeypatch, paths, capsys):
    paths['v2'] = os.path.join(paths['out'], 'nope.bk2')
    assert run_exit(monkeypatch, paths) == 1
    assert 'v2 not found' in capsys.readouterr().out


def test_missing_notice_video_exits_1(monkeypatch, paths, capsys):
    paths['v1'] = os.path.join(paths['out'], 'nope.stream')
    assert run_exit(monkeypatch, paths) == 1
    assert 'vanilla notice' in capsys.readouterr().out


def test_missing_base_container_exits_1(monkeypatch, paths, capsys):
    paths['base'] = os.path.join(paths['out'], 'nope.patch')
    assert run_exit(monkeypatch, paths) == 1
    assert 'base container not found' in capsys.readouterr().out


@pytest.mark.parametrize('key,invalid_magic,error', [
    ('wem', b'OggS', 'wem must be RIFF'),
    ('v1', b'RIFF', 'video1 must be BINK2'),
    ('v2', b'RIFF', 'video2 must be BINK2'),
])
def test_invalid_magic_is_rejected(monkeypatch, paths, capsys, existing_outputs, key, invalid_magic, error):
    Path(paths[key]).write_bytes(invalid_magic + b'\x00' * 100)
    assert run_exit(monkeypatch, paths) == 1
    assert error in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


@pytest.mark.parametrize('video,error', [
    pytest.param(make_video2()[:0x4F], 'video2 header is too short', id='truncated-header'),
    pytest.param(make_video2(frames=0), 'video2 has zero frames', id='zero-frames'),
    pytest.param(make_video2(flags=0x40010), 'flags 0x00040010, expected 0x40012', id='wrong-slices'),
    pytest.param(make_video2(flags=0x08040012), 'flags 0x08040012, expected 0x40012', id='extra-flag'),
])
def test_invalid_video2_header_preserves_outputs(monkeypatch, paths, capsys, existing_outputs, video, error):
    Path(paths['v2']).write_bytes(video)
    assert run_exit(monkeypatch, paths) == 1
    assert error in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


def test_truncated_base_is_rejected(monkeypatch, paths, capsys, existing_outputs):
    Path(paths['base']).write_bytes(bytes(0x030B))
    assert run_exit(monkeypatch, paths) == 1
    assert 'base container is too short' in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


@pytest.mark.parametrize('reported_size,field', [(0x100000000, 'WAV size'), (0xFFFFFFFF, 'video1 offset ref')])
def test_out_of_range_container_fields_are_rejected(monkeypatch, paths, capsys, reported_size, field):
    media_length = mfp.media_length

    def report_large_wem(source, magic, error):
        length = media_length(source, magic, error)
        return reported_size if source.name == paths['wem'] else length

    monkeypatch.setattr(mfp, 'media_length', report_large_wem)
    assert run_exit(monkeypatch, paths) == 1
    assert f'{field} exceeds the unsigned 32-bit range' in capsys.readouterr().out
    assert list(Path(paths['out']).iterdir()) == []


@pytest.mark.parametrize('size_delta,error', [(-1, 'input grew'), (1, 'input became shorter')])
def test_input_length_change_preserves_outputs(monkeypatch, paths, capsys, existing_outputs, size_delta, error):
    video2_length = mfp.video2_length

    def report_changed_video_size(source):
        return video2_length(source) + size_delta

    monkeypatch.setattr(mfp, 'video2_length', report_changed_video_size)
    assert run_exit(monkeypatch, paths) == 1
    assert error in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


def test_short_stream_write_preserves_outputs(monkeypatch, paths, capsys, existing_outputs):
    def short_write_open(path, mode):
        file = open(path, mode)
        if mode == 'wb' and Path(path).suffix == '.stream':
            write = file.write

            def short_write(data):
                return write(data[:-1])

            file.write = short_write
        return file

    monkeypatch.setattr(mfp, 'open', short_write_open, raising=False)
    assert run_exit(monkeypatch, paths) == 1
    assert 'short write' in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


@pytest.mark.parametrize('offset,data,error', [
    pytest.param(None, b'', 'wrong length', id='length'),
    pytest.param(0, b'KB2m', 'video2 must be BINK2', id='video2-magic'),
    pytest.param(0x08, struct.pack('<I', 0), 'video2 has zero frames', id='video2-frames'),
    pytest.param(0x24, struct.pack('<I', 0x40010), 'video2 has flags 0x00040010', id='video2-flags'),
])
def test_invalid_staged_stream_preserves_outputs(monkeypatch, paths, capsys, existing_outputs, offset, data, error):
    verify_stream = mfp.verify_stream

    def corrupt_stream_then_verify(path, length, v1_off, v2_off):
        with open(path, 'r+b') as stream:
            if offset is None:
                stream.truncate(length - 1)
            else:
                stream.seek(v2_off + offset)
                stream.write(data)
        verify_stream(path, length, v1_off, v2_off)

    monkeypatch.setattr(mfp, 'verify_stream', corrupt_stream_then_verify)
    assert run_exit(monkeypatch, paths) == 1
    assert error in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


def test_invalid_staged_patch_offset_preserves_outputs(monkeypatch, paths, capsys, existing_outputs):
    verify_patch = mfp.verify_patch

    def corrupt_patch_then_verify(path, length, fields):
        with open(path, 'r+b') as patch:
            patch.seek(0x02C0)
            patch.write(bytes(4))
        verify_patch(path, length, fields)

    monkeypatch.setattr(mfp, 'verify_patch', corrupt_patch_then_verify)
    assert run_exit(monkeypatch, paths) == 1
    assert 'written patch has the wrong video2 offset' in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


@pytest.mark.parametrize('has_previous_patch', [True, False])
def test_final_stream_replacement_failure_restores_outputs(monkeypatch, paths, capsys, existing_outputs, has_previous_patch):
    out_patch = Path(paths['out']) / PATCH_NAME
    out_stream = Path(paths['out']) / (PATCH_NAME + '.stream')
    if not has_previous_patch:
        out_patch.unlink()
        del existing_outputs[out_patch]
    replace = os.replace

    def fail_final_stream_replace(source, destination):
        if destination == out_stream:
            raise PermissionError('simulated stream replacement failure')
        return replace(source, destination)

    monkeypatch.setattr(mfp.os, 'replace', fail_final_stream_replace)
    assert run_exit(monkeypatch, paths) == 1
    assert 'simulated stream replacement failure' in capsys.readouterr().out
    assert_outputs_preserved(existing_outputs)


def test_output_cannot_overwrite_base(monkeypatch, paths, capsys):
    out = Path(paths['out'])
    out.mkdir()
    base = out / PATCH_NAME
    Path(paths['base']).replace(base)
    paths['base'] = str(base)

    assert run_exit(monkeypatch, paths) == 1
    assert 'output path matches an input file' in capsys.readouterr().out
    assert_outputs_preserved({base: bytes(BASE_SIZE)})


def test_output_cannot_alias_media_through_hard_link(monkeypatch, paths, capsys):
    out = Path(paths['out'])
    out.mkdir()
    stream = out / (PATCH_NAME + '.stream')
    try:
        os.link(paths['v1'], stream)
    except OSError as exc:
        pytest.skip(f'cannot create a hard link in the test directory: {exc}')

    assert run_exit(monkeypatch, paths) == 1
    assert 'output path matches an input file' in capsys.readouterr().out
    assert Path(paths['v1']).samefile(stream)
    assert_outputs_preserved({stream: make_bk2(V1_LEN, 0x0A)})
