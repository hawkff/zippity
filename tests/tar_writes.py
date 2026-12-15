#!/usr/bin/env python3
"""tar archives, plain or compressed, and single compressed files are created, edited, and
saved like ZIP archives, without passwords or volumes."""
import io
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

BINARY = Path(__file__).resolve().parents[1] / 'target/debug/zippity'


def call(op, good=True, **values):
    result = subprocess.run([BINARY], input=json.dumps({'op': op, **values}).encode(), capture_output=True, timeout=90)
    assert (result.returncode == 0) == good, (op, result.stderr.decode())
    return json.loads(result.stdout.splitlines()[-1]) if good else json.loads(result.stderr)


def content(archive, revision, member):
    """What a member holds, copied out."""
    with tempfile.TemporaryDirectory() as out:
        call('copy', archive=str(archive), revision=revision, member=member, destination=str(Path(out) / 'member'))
        return (Path(out) / 'member').read_bytes()


def plain(index):
    """The paths of the files that are not links."""
    return {e['path'] for e in index['entries'] if not e['directory'] and 'link' not in e}


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    source = root / 'files'
    (source / 'folder').mkdir(parents=True)
    (source / 'folder/one.txt').write_text('one\n')
    (source / 'remove.txt').write_text('remove\n')
    (source / 'replace.txt').write_text('before\n')
    (source / 'empty.txt').touch()
    (source / 'empty-folder').mkdir()
    (source / 'link').symlink_to('replace.txt')
    replacement = root / 'replace.txt'
    replacement.write_text('after\n')
    zstd = shutil.which('zstd')
    files = {'files/folder/one.txt', 'files/remove.txt', 'files/replace.txt', 'files/empty.txt'}
    for format in ['tar', 'tar.gz', 'tar.bz2', 'tar.xz'] + (['tar.zst'] if zstd else []):
        archive = root / ('made.' + format)
        created = call('create', sources=[str(source)], destination=str(archive), format=format, options={'level': 5})
        assert Path(created['path']) == archive
        index = call('list', archive=str(archive))
        assert index['source']['format'] == format and index['hidden'] == 0, index['source']
        assert plain(index) == files, (format, index['entries'])
        assert next(e for e in index['entries'] if e['path'] == 'files/link')['link'] == 'replace.txt'
        assert any(e['path'] == 'files/empty-folder' and e['directory'] for e in index['entries'])
        # Other tools read the archive, and it names no owner: 7zz stores neither the name
        # nor the number of the user who made it.
        if format != 'tar.zst':
            with tarfile.open(archive) as other:
                assert files <= set(other.getnames()), (format, other.getnames())
                assert all((m.uname, m.gname, m.uid, m.gid) == ('', '', 0, 0) for m in other.getmembers()), format
        original = archive.read_bytes()
        additions = call('stage', sources=[str(replacement)], prefix='files')
        changes = [{'kind': 'rename', 'from': 'files/folder', 'to': 'renamed'}, {'kind': 'delete', 'path': 'files/remove.txt'}, *additions]
        overlay = call('plan', archive=str(archive), revision=index['source']['revision'], changes=changes)
        assert archive.read_bytes() == original
        saved = call('apply', archive=str(archive), revision=index['source']['revision'], changes=changes)
        assert saved['source']['format'] == format
        assert {e['path'] for e in saved['entries']} == {e['path'] for e in overlay}
        assert plain(saved) == {'renamed/one.txt', 'files/replace.txt', 'files/empty.txt'}, (format, saved['entries'])
        assert content(archive, saved['source']['revision'], 'files/replace.txt') == b'after\n'
        call('check', archive=str(archive), revision=saved['source']['revision'])
        before = archive.read_bytes()
        call('apply', good=False, archive=str(archive), revision=index['source']['revision'], changes=changes)
        assert archive.read_bytes() == before and not list(root.glob('.zippity-write-*'))
        # These formats take a level and nothing else.
        for extra in ({'password': 'secret'}, {'options': {'level': 5, 'volume_bytes': 1024 * 1024}}, {'options': {'level': 5, 'method': 'lzma'}}):
            refused = root / ('refused.' + format)
            request = {'sources': [str(source)], 'destination': str(refused), 'format': format, 'options': {'level': 5}, **extra}
            assert call('create', good=False, **request)['kind'] == 'request' and not refused.exists(), (format, extra)

    # tar often stores its names with a leading ./, and 7zz finds such a member neither to
    # delete it nor to replace it, so a save gives those members their plain names first.
    dotted = root / 'dotted.tar.gz'
    with tarfile.open(dotted, 'w:gz') as archive:
        archive.add(source, arcname='.')
    index = call('list', archive=str(dotted))
    assert plain(index) == {name[len('files/'):] for name in files}, index['entries']
    changes = [*call('stage', sources=[str(replacement)]), {'kind': 'delete', 'path': 'remove.txt'}, {'kind': 'delete', 'path': 'folder'},
        {'kind': 'rename', 'from': 'empty.txt', 'to': 'moved/empty.txt'}]
    saved = call('apply', archive=str(dotted), revision=index['source']['revision'], changes=changes)
    assert {e['path'] for e in saved['entries']} == {'replace.txt', 'link', 'empty-folder', 'moved', 'moved/empty.txt'}, saved['entries']
    assert content(dotted, saved['source']['revision'], 'replace.txt') == b'after\n'

    # A save leaves the other members as they are stored, with their owners and times.
    owned = root / 'owned.tar'
    with tarfile.open(owned, 'w') as archive:
        for name in ('keep.txt', 'drop.txt'):
            info = tarfile.TarInfo(name)
            info.size, info.uid, info.gid, info.uname, info.gname, info.mode, info.mtime = 5, 1234, 5678, 'alice', 'staff', 0o640, 1_600_000_000
            archive.addfile(info, io.BytesIO(b'data\n'))
    index = call('list', archive=str(owned))
    call('apply', archive=str(owned), revision=index['source']['revision'], changes=[{'kind': 'delete', 'path': 'drop.txt'}])
    with tarfile.open(owned) as archive:
        (kept,) = archive.getmembers()
        stored = (kept.name, kept.uid, kept.gid, kept.uname, kept.gname, kept.mode, kept.mtime)
        assert stored == ('keep.txt', 1234, 5678, 'alice', 'staff', 0o640, 1_600_000_000), stored

    # A single compressed file holds one file and cannot be edited.
    for format in ['gz', 'bz2', 'xz'] + (['zst'] if zstd else []):
        archive = root / ('replace.txt.' + format)
        call('create', sources=[str(replacement)], destination=str(archive), format=format, options={'level': 9})
        index = call('list', archive=str(archive))
        assert index['source']['format'] == format and len(index['entries']) == 1, index
        member = index['entries'][0]['path']
        assert content(archive, index['source']['revision'], member) == b'after\n'
        for sources in ([str(source)], [str(replacement), str(source / 'remove.txt')]):
            several = root / ('several.' + format)
            error = call('create', good=False, sources=sources, destination=str(several), format=format, options={'level': 5})
            assert error['kind'] == 'request' and not several.exists(), (format, error)
        error = call('apply', good=False, archive=str(archive), revision=index['source']['revision'], changes=[{'kind': 'delete', 'path': member}])
        assert error['kind'] == 'unsupported', error
        # A file named like a tool's sign for standard input is still read as that file.
        dash = root / 'dash' / '-'
        dash.parent.mkdir(exist_ok=True)
        dash.write_text('a file named -\n')
        archive = root / ('dash.' + format)
        call('create', sources=[str(dash)], destination=str(archive), format=format, options={'level': 5})
        index = call('list', archive=str(archive))
        assert content(archive, index['source']['revision'], index['entries'][0]['path']) == b'a file named -\n', format

    # The payload of a single compressed file is never a Finder metadata folder.
    payload = root / '__MACOSX'
    payload.write_bytes(b'ordinary data')
    for format in ('gz', 'xz'):
        archive = root / ('__MACOSX.' + format)
        call('create', sources=[str(payload)], destination=str(archive), format=format, options={})
        index = call('list', archive=str(archive))
        (entry,) = index['entries']
        assert content(archive, index['source']['revision'], entry['path']) == payload.read_bytes()

    # Save As writes any readable archive into a tar, and formats without a writer are refused.
    index = call('list', archive=str(root / 'made.tar'))
    result = call('convert', archive=str(root / 'made.tar'), revision=index['source']['revision'],
        destination=str(root / 'converted.tar.gz'), format='tar.gz', options={'level': 5})
    converted = call('list', archive=result['path'])
    assert converted['source']['format'] == 'tar.gz'
    assert {e['path'] for e in converted['entries']} == {e['path'] for e in index['entries']}
    error = call('create', good=False, sources=[str(source)], destination=str(root / 'made.tar.lzma'), format='tar.lzma', options={'level': 5})
    assert error['kind'] == 'unsupported', error
    assert not list(root.glob('.zippity-write-*')), 'Private staging was left behind'
    print('tar archives and single compressed files are created, edited, and saved')
