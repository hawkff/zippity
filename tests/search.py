#!/usr/bin/env python3
"""Searching the data of members, in formats that decode one by one and as a stream."""
import bz2
from pathlib import Path
import subprocess
import tarfile
import tempfile
import zipfile

from common import call

with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    tree = root / 'tree'
    (tree / 'docs').mkdir(parents=True)
    # The text crosses the 1 MiB that the helper reads at a time.
    texts = {'a.txt': 'first\nThe Needle is here\nneedle again\n', 'docs/b.txt': 'nothing\n', 'docs/empty.txt': '',
        'docs/big.txt': 'x' * (1024 * 1024 - 3) + 'needle\n', 'docs/c.txt': '\n' * 9 + 'Grüße, NEEDLE\n'}
    for name, text in texts.items():
        (tree / name).write_text(text)
    for format in ('zip', '7z'):
        subprocess.run(['7zz', 'a', '-bso0', f'-t{format}', str(root / f'x.{format}'), '.'], cwd=tree, check=True)
    subprocess.run(['7zz', 'a', '-bso0', '-psecret', str(root / 'locked.zip'), '.'], cwd=tree, check=True)
    with tarfile.open(root / 'x.tar.gz', 'w:gz') as archive:
        archive.add(tree, arcname='.')
    # A hidden member's data is never searched, and never shifts what is.
    with zipfile.ZipFile(root / 'hidden.zip', 'w') as archive:
        archive.writestr('../outside.txt', 'needle\n')
        for name, text in texts.items():
            archive.writestr(name, text)
    for name, password in (('x.zip', None), ('x.7z', None), ('x.tar.gz', None), ('hidden.zip', None), ('locked.zip', 'secret')):
        archive = str(root / name)
        revision = call('list', archive=archive)['source']['revision']

        def search(text, **values):
            found = call('search', archive=archive, revision=revision, password=password, text=text, **values)
            return {match['path']: match['line'] for match in found['matches']}

        assert search('needle') == {'a.txt': 2, 'docs/big.txt': 1, 'docs/c.txt': 10}, name
        assert search('Needle') == {'a.txt': 2} and search('grüße') == search('Grüße') == {'docs/c.txt': 10} and search('GRÜSSE') == {}, name
        assert search('no such text') == {}, name
    assert call('search', good=False, archive=archive, revision=revision, text='needle')['kind'] == 'password'
    assert call('search', good=False, archive=archive, revision=revision, password='secret', text='')['kind'] == 'request'
    assert call('search', good=False, archive=archive, revision='stale', password='secret', text='needle')['kind'] == 'changed'
    # The size of a bzip2 file's member is unknown until it is decoded.
    (root / 'one.txt.bz2').write_bytes(bz2.compress(b'line\nneedle\n'))
    revision = call('list', archive=str(root / 'one.txt.bz2'))['source']['revision']
    assert call('search', archive=str(root / 'one.txt.bz2'), revision=revision, text='needle') == {'done': 12, 'matches': [{'path': 'one.txt', 'line': 2}]}
    print('Text inside members is found with its line, across reads and never across members')
