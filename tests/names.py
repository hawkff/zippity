#!/usr/bin/env python3
"""Member names in encodings older than UTF-8 are shown as the chosen encoding reads them,
and 7zz still finds the members under the names it printed."""
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import zipfile

BINARY = Path(__file__).resolve().parents[1] / 'target/debug/zippity'


def call(op, good=True, **values):
    result = subprocess.run([BINARY], input=json.dumps({'op': op, **values}).encode(), capture_output=True, timeout=90)
    assert (result.returncode == 0) == good, (op, result.stderr.decode())
    return json.loads(result.stdout.splitlines()[-1]) if good else json.loads(result.stderr)


def legacy(path, members, encoding):
    """A ZIP that stores its names in `encoding`, without the flag that marks UTF-8."""
    stored = {}
    with zipfile.ZipFile(path, 'w') as archive:
        for number, (name, body) in enumerate(members.items()):
            raw = name.encode(encoding)
            stand_in = chr(ord('A') + number) * len(raw)
            stored[stand_in.encode()] = raw
            archive.writestr(stand_in, body)
    data = path.read_bytes()
    for stand_in, raw in stored.items():
        assert data.count(stand_in) == 2, stand_in
        data = data.replace(stand_in, raw)
    path.write_bytes(data)


def raw_names(path):
    """The names as the archive stores them: bytes, and whether they are marked as UTF-8."""
    with zipfile.ZipFile(path) as archive:
        return {(info.orig_filename.encode('utf-8' if info.flag_bits & 0x800 else 'cp437'), bool(info.flag_bits & 0x800)) for info in archive.infolist()}


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    # The last bytes of 表 and ソ are a backslash's, and 一覧 holds bytes that read as UTF-8.
    japanese = root / 'japanese.zip'
    members = {'一覧表.txt': 'table', 'フォルダ/ソース.txt': 'source', '残る.txt': 'stays', 'plain.txt': 'plain'}
    legacy(japanese, members, 'shift_jis')
    # As stored, a name with a backslash is hidden, and the other shows 7zz's stand-ins.
    stored = call('list', archive=str(japanese))
    assert 'plain.txt' in {e['path'] for e in stored['entries']} and len(stored['entries']) == 2 and stored['hidden'] == 2, stored
    index = call('list', archive=str(japanese), names='shift_jis')
    assert {e['path'] for e in index['entries']} == {*members, 'フォルダ'} and index['hidden'] == 0, index['entries']
    revision = index['source']['revision']
    for member, body in members.items():
        out = root / 'out.txt'
        call('copy', archive=str(japanese), revision=revision, member=member, destination=str(out), names='shift_jis', overwrite=True)
        assert out.read_text() == body, member
    everything = root / 'everything'
    (everything / 'フォルダ').mkdir(parents=True)
    report = call('copy_many', archive=str(japanese), revision=revision, names='shift_jis',
        files=[{'member': member, 'destination': str(everything / member)} for member in members])
    assert report['done'] == sum(map(len, members.values()))
    assert all((everything / member).read_text() == body for member, body in members.items())
    info = call('info', archive=str(japanese), revision=revision, member='フォルダ', names='shift_jis')
    assert (info['files'], info['size']) == (1, len('source')), info

    # A kept listing serves only the encoding it was read in.
    cache = call('cache')['path']
    try:
        request = {'archive': str(japanese), 'revision': revision, 'member': '一覧表.txt', 'destination': str(root / 'kept.txt'), 'cache': cache}
        call('copy', **request, names='shift_jis')
        assert call('copy', good=False, **request, overwrite=True)['kind'] == 'missing'
        assert call('copy', good=False, **request, overwrite=True, names='gbk')['kind'] == 'missing'
        call('copy', **request, overwrite=True, names='shift_jis')
    finally:
        call('clean_cache', directory=cache)

    # A save finds the members under their stored names. It leaves the names it does not
    # touch as they are stored, and writes a new name as UTF-8.
    changes = [{'kind': 'delete', 'path': '一覧表.txt'}, {'kind': 'rename', 'from': 'フォルダ/ソース.txt', 'to': '新しい.txt'}]
    saved = call('apply', archive=str(japanese), revision=revision, changes=changes, names='shift_jis')
    assert {e['path'] for e in saved['entries'] if not e['directory']} == {'plain.txt', '残る.txt', '新しい.txt'}, saved['entries']
    kept = {(b'plain.txt', False), ('残る.txt'.encode('shift_jis'), False), ('新しい.txt'.encode(), True)}
    assert kept <= raw_names(japanese), raw_names(japanese)
    # A replacement takes the place of the member stored under the old bytes of its name.
    replacement = root / '残る.txt'
    replacement.write_text('replaced')
    replaced = call('apply', archive=str(japanese), revision=saved['source']['revision'], names='shift_jis',
        changes=call('stage', sources=[str(replacement)]))
    assert {e['path'] for e in replaced['entries']} == {e['path'] for e in saved['entries']}, replaced['entries']
    call('copy', archive=str(japanese), revision=replaced['source']['revision'], member='残る.txt', names='shift_jis',
        destination=str(root / 'replaced.txt'))
    assert (root / 'replaced.txt').read_text() == 'replaced'
    assert ('残る.txt'.encode('shift_jis'), False) not in raw_names(japanese), raw_names(japanese)

    # A link's listed target is read in the encoding of the names, so the link still leads
    # to its file.
    old_tar = root / 'japanese.tar'
    with tarfile.open(old_tar, 'w', format=tarfile.GNU_FORMAT, encoding='shift_jis') as archive:
        target = tarfile.TarInfo('残る.txt')
        target.size = 5
        archive.addfile(target, io.BytesIO(b'stays'))
        link = tarfile.TarInfo('近道')
        link.type, link.linkname = tarfile.SYMTYPE, '残る.txt'
        archive.addfile(link)
    index = call('list', archive=str(old_tar), names='shift_jis')
    assert {e['path']: e.get('link') for e in index['entries']} == {'残る.txt': None, '近道': '残る.txt'}, index['entries']
    linked = root / 'linked'
    linked.mkdir()
    call('copy_many', archive=str(old_tar), revision=index['source']['revision'], names='shift_jis', root=str(linked),
        files=[{'member': name, 'destination': str(linked / name)} for name in ('残る.txt', '近道')])
    assert os.readlink(linked / '近道') == '残る.txt' and (linked / '近道').read_text() == 'stays'

    # Each encoding reads its own bytes, and a label nothing knows is refused.
    for label, encoding, name in (('gbk', 'gbk', '中文/测试.txt'), ('big5', 'big5', '中文/測試.txt'), ('euc-kr', 'euc-kr', '한국어.txt'),
            ('ibm866', 'cp866', 'Привет.txt'), ('windows-1251', 'cp1251', 'Привет.txt'), ('windows-1252', 'cp1252', 'café.txt'), ('cp437', 'cp437', 'café ░.txt')):
        archive = root / (label + '.zip')
        legacy(archive, {name: 'x', 'ascii.txt': 'y'}, encoding)
        index = call('list', archive=str(archive), names=label)
        assert {name, 'ascii.txt'} <= {e['path'] for e in index['entries']} and index['hidden'] == 0, (label, index['entries'])
    assert call('list', good=False, archive=str(japanese), names='no-such-encoding')['kind'] == 'request'
    # A name that is valid UTF-8 has no byte to read again and stays as it is.
    modern = root / 'modern.zip'
    with zipfile.ZipFile(modern, 'w') as archive:
        archive.writestr('日本語.txt', 'x')
    assert [e['path'] for e in call('list', archive=str(modern), names='shift_jis')['entries']] == ['日本語.txt']
    print('Names in older encodings are listed, copied, and saved under the chosen encoding')
