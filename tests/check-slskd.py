import os
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from api import Problem
from slskd import candidates, check_batch, open_file


def refuses(fn):
    try:
        fn()
    except (Problem, OSError):
        return
    raise AssertionError('unsafe selection accepted')


peer = {'username': 'reader', 'files': [
    {'filename': 'Book\\10.mp3', 'size': 10}, {'filename': 'Book\\2.mp3', 'size': 2},
    {'filename': 'Book\\1.mp3', 'size': 1, 'isLocked': True},
    {'filename': 'Book\\..\\outside.mp3', 'size': 7}, {'filename': 'Book\\cover.exe', 'size': 1},
    {'filename': 'Book\\Novel.epub', 'size': 3}, {'filename': 'Book\\Novel.m4b', 'size': 6},
]}
audio, m4b = candidates([peer], 'audiobook')
assert [f['name'] for f in audio['files']] == ['2.mp3', '10.mp3']
assert m4b['title'] == 'Novel.m4b'
assert [f['title'] for f in candidates([peer], 'ebook')] == ['Novel.epub']
identifier = str(uuid4())
transfers = [dict(batchId=identifier, username='reader', filename=f['filename'], size=f['size'],
                  bytesTransferred=f['size'], state='Completed, Succeeded') for f in audio['files']]
batch = dict(id=identifier, username='reader', transfers=transfers, options={'destination': 'bookorbit/' + identifier})
assert check_batch(batch, identifier, audio) == ('ready', 12)
for change in [dict(username='other'), dict(transfers=transfers[:1]), dict(options={'destination': 'music'})]:
    refuses(lambda: check_batch(dict(batch, **change), identifier, audio))
transfers[0].update(state='InProgress', bytesTransferred=1)
assert check_batch(batch, identifier, audio) == ('downloading', 11)
transfers[0].update(state='Completed, Errored')
refuses(lambda: check_batch(batch, identifier, audio))
with TemporaryDirectory() as tmp:
    root = Path(tmp)
    directory = root / identifier
    directory.mkdir()
    entry = audio['files'][0]
    file = directory / entry['name']
    file.write_bytes(b'ab')
    with open_file(root, identifier, entry) as stream:
        assert stream.read() == b'ab'
    refuses(lambda: open_file(root, identifier, dict(entry, size=3)))
    refuses(lambda: open_file(root, identifier, dict(entry, name='../music')))
    music = root / 'music'
    music.write_bytes(b'cd')
    file.unlink()
    file.symlink_to(music)
    refuses(lambda: open_file(root, identifier, entry))
    file.unlink()
    os.link(music, file)
    refuses(lambda: open_file(root, identifier, entry))
    directory.rename(root / 'other')
    directory.symlink_to(root / 'other')
    refuses(lambda: open_file(root, identifier, entry))
