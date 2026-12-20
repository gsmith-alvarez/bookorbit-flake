"""Offline worker and packaged server: resume a real staged multi-track job over a private socket."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from uuid import uuid4

from waitress import create_server
from api import Api, Problem
from slskd import BATCHES, candidates, cancellations
from worker import Store, create_app


def refused(action):
    try:
        action()
    except Problem as exc:
        assert exc.status == 409
    else:
        raise AssertionError('unsafe batch accepted')


names = ['01 of 02.mp3', '02 of 02.mp3']
peer = dict(username='reader', hasFreeUploadSlot=True, queueLength=0, files=[
    dict(filename='Fables\\' + name, size=3, bitRate=128) for name in names
])
item, = candidates([peer], 'audiobook')
assert item['automatic'] and item['bitrateKbps'] == 128
for update in [dict(queueLength=1), dict(files=peer['files'][:1]), dict(lockedFiles=[peer['files'][0]]),
               dict(files=[dict(f, filename=f['filename'].replace(' of 02', '')) for f in peer['files']])]:
    assert not candidates([dict(peer, **update)], 'audiobook')[0]['automatic']

with TemporaryDirectory() as tmp:
    root = Path(tmp)
    store = Store(root)
    row, = store.remember([item])
    guid = row['guid']
    assert 'reader' not in str(row) and 'filename' not in str(row)
    assert store.remember([dict(item, automatic=False)])[0]['guid'] == guid
    job = sha256(f'7:{guid}'.encode()).hexdigest()
    with ThreadPoolExecutor(4) as pool:
        claims = list(pool.map(lambda _: store.job(job, guid), range(8)))
    assert sum(fresh for fresh, *_ in claims) == 1
    _, batch, _, _ = claims[0]
    assert all(b == batch for _, b, *_ in claims)
    refused(lambda: store.job(job, 'f' * 64))
    transfers = [dict(id=str(uuid4()), username='reader', filename=f['filename'], batchId=batch,
                      size=3, state='Queued') for f in peer['files']]
    transfers[0]['state'] = 'Completed, Succeeded'
    snapshot = dict(id=batch, username='reader', options=dict(destination='bookorbit/' + batch), transfers=transfers)
    assert cancellations(snapshot, batch, item) == [f"/transfers/downloads/reader/{transfers[1]['id']}?remove=false"]
    for change in [dict(filename='music.mp3'), dict(username='another'), dict(batchId=str(uuid4())), dict(size=4)]:
        changed = dict(snapshot, transfers=[transfers[0], dict(transfers[1], **change)])
        refused(lambda: cancellations(changed, batch, item, allow_subset=True))

    # Expired searches cannot start new jobs. An already claimed one survives a process restart.
    with sqlite3.connect(store.path) as db:
        db.execute('UPDATE selections SET expires=0')
    db.close()
    refused(lambda: store.job('a' * 64, guid))
    directory = root / batch
    directory.mkdir()
    for name, data in zip(names, [b'one', b'two']):
        (directory / name).write_bytes(data)
    store.mark(job, 'ready')
    sock = str(root / 'worker.sock')
    server = create_server(create_app(Api(1, '', '/api/v0'), Store(root), root), unix_socket=sock)
    thread = Thread(target=server.run, daemon=True)
    thread.start()
    try:
        subprocess.run(['node', '--input-type=module'], input=Path(sys.argv[1]).read_bytes(), check=True, timeout=20,
                       env=dict(os.environ, BOOKORBIT_SOULSEEK_SOCKET=sock, GUID=guid, STAGING=str(root / 'stage')))
    finally:
        server.close()
    assert (directory / names[0]).read_bytes() == b'one'

    def job_state(identifier):
        with sqlite3.connect(store.path) as db:
            return db.execute('SELECT state FROM jobs WHERE id=?', (identifier,)).fetchone()[0]

    def batch_snapshot(batch_id, state='InProgress', received=0, tid=None):
        tid = tid or str(uuid4())
        return dict(
            id=batch_id, username='reader', options=dict(destination='bookorbit/' + batch_id),
            transfers=[dict(id=tid if idx == 0 else str(uuid4()), username='reader',
                            filename=f['filename'], batchId=batch_id, size=f['size'],
                            bytesTransferred=f['size'] if state == 'Completed, Succeeded' else received,
                            state=state) for idx, f in enumerate(item['files'])],
        )

    class FakeSlskd:
        def __init__(self, on_get=None, on_post=None, on_delete=None):
            self.calls = []
            self.on_get = on_get
            self.on_post = on_post
            self.on_delete = on_delete

        def get(self, path):
            self.calls.append(('GET', path))
            if self.on_get is None:
                raise AssertionError(f'unexpected GET {path}')
            return self.on_get(path)

        def post(self, path, data):
            self.calls.append(('POST', path))
            if self.on_post is None:
                raise AssertionError(f'unexpected POST {path}')
            return self.on_post(path, data)

        def send(self, method, path):
            self.calls.append((method, path))
            if method == 'DELETE' and self.on_delete is not None:
                return self.on_delete(path)
            raise AssertionError(f'unexpected {method} {path}')

    # Re-seed selection for crash-recovery regression tests.
    store.remember([item])

    # (a1) Crash before slskd received submit: GET 404 -> POST submits once -> submitted -> ready on GET.
    job_a = sha256(f'11:{guid}'.encode()).hexdigest()
    _, batch_a, _, state_a = store.job(job_a, guid)
    assert state_a == 'pending'
    dir_a = root / batch_a
    dir_a.mkdir()
    for name, data in zip(names, [b'one', b'two']):
        (dir_a / name).write_bytes(data)
    fake_a = FakeSlskd(
        on_get=lambda p: (_ for _ in ()).throw(Problem('missing', 502, upstream_status=404)),
        on_post=lambda p, d: {'batch': batch_snapshot(batch_a), 'failures': []},
    )
    client_a = create_app(fake_a, store, root).test_client()
    res = client_a.post(f'/jobs/{job_a}', json={'guid': guid})
    assert res.status_code == 200 and res.get_json()['state'] == 'downloading'
    assert fake_a.calls == [('GET', f'{BATCHES}/{batch_a}'), ('POST', BATCHES)]
    assert job_state(job_a) == 'submitted'
    fake_a.calls.clear()
    fake_a.on_get = lambda p: batch_snapshot(batch_a, state='Completed, Succeeded')
    res = client_a.get(f'/jobs/{job_a}')
    assert res.status_code == 200 and res.get_json()['state'] == 'ready'
    assert fake_a.calls == [('GET', f'{BATCHES}/{batch_a}')]
    assert job_state(job_a) == 'ready'

    # (a2) Resume unsubmitted pending job via GET: GET 404 -> submits once and marks submitted.
    job_a2 = sha256(f'12:{guid}'.encode()).hexdigest()
    _, batch_a2, _, state_a2 = store.job(job_a2, guid)
    assert state_a2 == 'pending'
    fake_a2 = FakeSlskd(
        on_get=lambda p: (_ for _ in ()).throw(Problem('missing', 502, upstream_status=404)),
        on_post=lambda p, d: {'batch': batch_snapshot(batch_a2), 'failures': []},
    )
    client_a2 = create_app(fake_a2, store, root).test_client()
    res = client_a2.get(f'/jobs/{job_a2}')
    assert res.status_code == 200 and res.get_json()['state'] == 'downloading'
    assert fake_a2.calls == [('GET', f'{BATCHES}/{batch_a2}'), ('POST', BATCHES)]
    assert job_state(job_a2) == 'submitted'

    # (b) Crash after slskd created batch before local state updated: GET 200 -> no duplicate POST.
    job_b = sha256(f'13:{guid}'.encode()).hexdigest()
    _, batch_b, _, state_b = store.job(job_b, guid)
    assert state_b == 'pending'
    fake_b = FakeSlskd(on_get=lambda p: batch_snapshot(batch_b))
    client_b = create_app(fake_b, store, root).test_client()
    res = client_b.post(f'/jobs/{job_b}', json={'guid': guid})
    assert res.status_code == 200 and res.get_json()['state'] == 'downloading'
    assert fake_b.calls == [('GET', f'{BATCHES}/{batch_b}')]
    assert job_state(job_b) == 'submitted'

    # (c) DELETE on unsubmitted pending job: GET 404 -> 204 cancelled.
    job_c = sha256(f'14:{guid}'.encode()).hexdigest()
    _, batch_c, _, state_c = store.job(job_c, guid)
    assert state_c == 'pending'
    fake_c = FakeSlskd(on_get=lambda p: (_ for _ in ()).throw(Problem('missing', 502, upstream_status=404)))
    client_c = create_app(fake_c, store, root).test_client()
    assert client_c.delete(f'/jobs/{job_c}').status_code == 204
    assert fake_c.calls == [('GET', f'{BATCHES}/{batch_c}')]
    assert job_state(job_c) == 'cancelled'
    assert client_c.get(f'/jobs/{job_c}').status_code == 409

    # (d) Non-404 error on pending job propagates 502 without re-submitting or cancelling.
    job_d = sha256(f'15:{guid}'.encode()).hexdigest()
    _, batch_d, _, state_d = store.job(job_d, guid)
    assert state_d == 'pending'
    fake_d = FakeSlskd(on_get=lambda p: (_ for _ in ()).throw(Problem('boom', 502, upstream_status=500)))
    client_d = create_app(fake_d, store, root).test_client()
    assert client_d.post(f'/jobs/{job_d}', json={'guid': guid}).status_code == 502
    assert client_d.delete(f'/jobs/{job_d}').status_code == 502
    assert fake_d.calls == [('GET', f'{BATCHES}/{batch_d}'), ('GET', f'{BATCHES}/{batch_d}')]
    assert job_state(job_d) == 'pending'

    # (e) DELETE on pending job that exists in slskd cancels its transfers and marks cancelled.
    tid_e = str(uuid4())
    job_e = sha256(f'16:{guid}'.encode()).hexdigest()
    _, batch_e, _, state_e = store.job(job_e, guid)
    assert state_e == 'pending'
    snap_e = batch_snapshot(batch_e, state='Queued', tid=tid_e)
    snap_e['transfers'][1]['state'] = 'Completed, Succeeded'
    fake_e = FakeSlskd(on_get=lambda p: snap_e, on_delete=lambda p: None)
    client_e = create_app(fake_e, store, root).test_client()
    assert client_e.delete(f'/jobs/{job_e}').status_code == 204
    assert fake_e.calls == [
        ('GET', f'{BATCHES}/{batch_e}'),
        ('DELETE', f'/transfers/downloads/reader/{tid_e}?remove=false'),
    ]
    assert job_state(job_e) == 'cancelled'
