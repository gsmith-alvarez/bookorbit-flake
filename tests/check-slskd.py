import os
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

import slskd
from api import Problem
from slskd import candidates, check_batch, open_file, search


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


def run_search(poll_fn, responses_fn=None):
    calls = []
    sid = None

    class FakeApi:
        def post(self, path, data):
            nonlocal sid
            assert path == '/searches'
            sid = data['id']
            calls.append(('POST', path))
            return data

        def get(self, path):
            calls.append(('GET', path))
            if path == f'/searches/{sid}?includeResponses=false':
                return poll_fn(sum(1 for m, p in calls if m == 'GET' and 'includeResponses=false' in p))
            if path == f'/searches/{sid}/responses':
                assert responses_fn is not None, 'unexpected /responses fetch'
                return responses_fn(sum(1 for m, p in calls if m == 'GET' and p.endswith('/responses')))
            raise AssertionError(f'unexpected GET {path}')

        def send(self, method, path):
            calls.append((method, path))
            assert method == 'PUT' and path == f'/searches/{sid}'

    original_sleep = slskd.time.sleep
    slskd.time.sleep = lambda _: None
    try:
        return search(FakeApi(), 'test query', 'ebook'), calls, sid
    finally:
        slskd.time.sleep = original_sleep


ebook_peer = {'username': 'reader', 'files': [{'filename': 'Book\\Novel.epub', 'size': 3}]}

# Intermediate polls stay lightweight and fetch /responses once after completion.
found, calls, sid = run_search(
    lambda n: {'isComplete': n >= 3, 'state': 'Completed, ResponseLimitReached' if n >= 3 else 'InProgress',
               'responseCount': 1 if n >= 3 else 0},
    lambda n: [ebook_peer],
)
assert [item['title'] for item in found] == ['Novel.epub']
assert calls == [
    ('POST', '/searches'),
    ('GET', f'/searches/{sid}?includeResponses=false'),
    ('GET', f'/searches/{sid}?includeResponses=false'),
    ('GET', f'/searches/{sid}?includeResponses=false'),
    ('GET', f'/searches/{sid}/responses'),
]

# Long-running search stops itself via PUT at elapsed == 12.
found, calls, sid = run_search(
    lambda n: {'isComplete': n >= 13, 'state': 'Completed, Cancelled' if n >= 13 else 'InProgress',
               'responseCount': 1 if n >= 13 else 0},
    lambda n: [ebook_peer],
)
assert [item['title'] for item in found] == ['Novel.epub']
assert ('PUT', f'/searches/{sid}') in calls
assert calls.index(('PUT', f'/searches/{sid}')) == 13
assert sum(1 for m, p in calls if m == 'GET' and p.endswith('/responses')) == 1

# Zero-response completed search skips /responses entirely.
found, calls, sid = run_search(lambda n: {'isComplete': True, 'state': 'Completed', 'responseCount': 0})
assert found == []
assert calls == [('POST', '/searches'), ('GET', f'/searches/{sid}?includeResponses=false')]

# Errored search fails 502 without fetching /responses.
try:
    run_search(lambda n: {'isComplete': True, 'state': 'Completed, Errored', 'responseCount': 1})
except Problem as exc:
    assert exc.status == 502
else:
    raise AssertionError('errored search accepted')

# Transient empty /responses after completion retries until persisted, without re-polling status.
found, calls, sid = run_search(
    lambda n: {'isComplete': True, 'state': 'Completed', 'responseCount': 1},
    lambda n: [] if n < 3 else [ebook_peer],
)
assert [item['title'] for item in found] == ['Novel.epub']
assert calls == [
    ('POST', '/searches'),
    ('GET', f'/searches/{sid}?includeResponses=false'),
    ('GET', f'/searches/{sid}/responses'),
    ('GET', f'/searches/{sid}/responses'),
    ('GET', f'/searches/{sid}/responses'),
]

# Persistent empty /responses after completion times out with 504.
try:
    run_search(lambda n: {'isComplete': True, 'state': 'Completed', 'responseCount': 1}, lambda n: [])
except Problem as exc:
    assert exc.status == 504
else:
    raise AssertionError('stalled responses accepted')

# Search that never completes issues PUT at elapsed == 12 and times out with 504.
try:
    run_search(lambda n: {'isComplete': False, 'state': 'InProgress', 'responseCount': 0})
except Problem as exc:
    assert exc.status == 504
else:
    raise AssertionError('incomplete search accepted')
