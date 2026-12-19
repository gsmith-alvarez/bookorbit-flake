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
from slskd import candidates, cancellations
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
