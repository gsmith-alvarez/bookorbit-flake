"""Private Unix-socket broker. Only this process sees the slskd credential and peer paths."""

from contextlib import closing
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
from threading import Lock
import time
from uuid import uuid4

from flask import Flask, abort, request, send_file
from waitress import serve

from api import Api, Problem
from slskd import BATCHES, FORMATS, cancellations, check_batch, open_file, search, submit


class Store:
    def __init__(self, state):
        self.path = state / 'worker.sqlite'
        with closing(sqlite3.connect(self.path)) as db:
            db.executescript('''
                CREATE TABLE IF NOT EXISTS selections (
                    guid TEXT PRIMARY KEY, candidate TEXT NOT NULL, expires INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, guid TEXT NOT NULL, batch TEXT UNIQUE NOT NULL,
                    candidate TEXT NOT NULL, state TEXT NOT NULL, updated INTEGER NOT NULL
                );
            ''')

    def remember(self, candidates):
        now = int(time.time())
        results = []
        with closing(sqlite3.connect(self.path)) as db, db:
            db.execute('DELETE FROM selections WHERE expires < ?', (now,))
            db.execute('DELETE FROM jobs WHERE updated < ?', (now - 30 * 86400,))
            for item in candidates:
                # A changed queue position or reported bitrate must not reset the tried-release key.
                identity = json.dumps([item['peer'], item['files']], sort_keys=True)
                guid = sha256(identity.encode()).hexdigest()
                db.execute('INSERT OR REPLACE INTO selections VALUES (?,?,?)',
                           (guid, json.dumps(item), now + 7200))
                results.append(dict(guid=guid, title=item['title'], format=item['format'],
                                    language=item.get('language'),
                                    automatic=item['automatic'], bitrateKbps=item.get('bitrateKbps'),
                                    fileCount=len(item['files']), sizeBytes=sum(f['size'] for f in item['files'])))
        return results

    def selection(self, guid):
        with closing(sqlite3.connect(self.path)) as db:
            row = db.execute('SELECT candidate FROM selections WHERE guid=? AND expires>=unixepoch()', (guid,)).fetchone()
        if not row:
            raise Problem('Expired selection', 409)
        return json.loads(row[0])

    def job(self, identifier, guid=None):
        # Commit the unique batch ID BEFORE submitting. Replays only reconcile
        # that batch, even when a timeout lost slskd's original reply.
        with closing(sqlite3.connect(self.path)) as db, db:
            fresh = False
            if guid is not None:
                fresh = db.execute('''INSERT INTO jobs SELECT ?,guid,?,candidate,'pending',unixepoch()
                    FROM selections WHERE guid=? AND expires>=unixepoch() ON CONFLICT(id) DO NOTHING''',
                    (identifier, str(uuid4()), guid)).rowcount == 1
            row = db.execute('SELECT guid,batch,candidate,state FROM jobs WHERE id=?', (identifier,)).fetchone()
        if not row or (guid is not None and row[0] != guid):
            raise Problem('Unknown or mismatched job', 409)
        return fresh, row[1], json.loads(row[2]), row[3]

    def mark(self, identifier, state):
        with closing(sqlite3.connect(self.path)) as db, db:
            db.execute('UPDATE jobs SET state=?,updated=unixepoch() WHERE id=?', (state, identifier))


def manifest(candidate):
    return [dict(name=f['name'], size=f['size']) for f in candidate['files']]


def create_app(api, store, root):
    app = Flask(__name__)
    app.config['MAX_CONTENT_LENGTH'] = 4096
    # One process, threaded waitress. Serialize operations on a job, not network-wide searches.
    locks = [Lock() for _ in range(64)]

    @app.errorhandler(Problem)
    def problem(error):
        return {'error': 'Soulseek operation failed'}, error.status

    @app.get('/health')
    def health():
        # /server additionally requires an administrator role; the application
        # snapshot exposes the same login flag to the normal read/write key.
        return {'ok': api.get('/application')['server']['isLoggedIn'] is True}

    @app.post('/search')
    def find():
        query, medium = request.json.get('query'), request.json.get('medium')
        if not isinstance(query, str) or not 3 <= len(query.strip()) <= 250 or medium not in FORMATS:
            abort(400)
        return {'results': store.remember(search(api, query, medium))}

    @app.get('/releases/<guid>')
    def inspect(guid):
        return {'files': manifest(store.selection(guid))}

    @app.route('/jobs/<identifier>', methods=['POST', 'GET', 'DELETE'])
    def transfer(identifier):
        guid = request.json.get('guid') if request.method == 'POST' else None
        if not re.fullmatch('[0-9a-f]{64}', identifier) or (request.method == 'POST' and not isinstance(guid, str)):
            abort(400)
        with locks[int(identifier, 16) % len(locks)]:
            fresh, batch_id, candidate, state = store.job(identifier, guid)
            files = manifest(candidate)
            total = sum(f['size'] for f in files)
            if request.method == 'DELETE':
                if state not in ('cancelled', 'ready'):
                    try:
                        batch = api.get(f'{BATCHES}/{batch_id}')
                    except Problem as exc:
                        if state == 'pending' and exc.upstream_status == 404:
                            store.mark(identifier, 'cancelled')
                            return '', 204
                        raise
                    for path in cancellations(batch, batch_id, candidate, allow_subset=True):
                        api.send('DELETE', path)
                    store.mark(identifier, 'cancelled')
                return '', 204
            if state == 'cancelled':
                abort(409)
            received = total
            batch_state = state
            if state != 'ready':
                def submit_batch():
                    response = submit(api, batch_id, candidate)
                    store.mark(identifier, 'submitted')
                    if response.get('failures'):
                        raise Problem('Incomplete batch', 409)
                    return response['batch']

                if fresh:
                    batch = submit_batch()
                elif state == 'pending':
                    try:
                        batch = api.get(f'{BATCHES}/{batch_id}')
                    except Problem as exc:
                        if exc.upstream_status != 404:
                            raise
                        batch = submit_batch()
                    else:
                        store.mark(identifier, 'submitted')
                else:
                    batch = api.get(f'{BATCHES}/{batch_id}')
                batch_state, received = check_batch(batch, batch_id, candidate)
                if batch_state == 'ready':
                    for entry in candidate['files']:
                        with open_file(root, batch_id, entry):
                            pass
                    store.mark(identifier, 'ready')
            return dict(state=batch_state, received=received, total=total,
                        files=files if batch_state == 'ready' else [])

    @app.get('/jobs/<identifier>/files/<int:index>')
    def content(identifier, index):
        _, batch_id, candidate, state = store.job(identifier)
        if state != 'ready' or index >= len(candidate['files']):
            abort(409)
        entry = candidate['files'][index]
        response = send_file(open_file(root, batch_id, entry), mimetype='application/octet-stream', conditional=False)
        response.content_length = entry['size']
        return response

    return app


if __name__ == '__main__':
    env = os.environ
    key = (Path(env['CREDENTIALS_DIRECTORY']) / 'slskd').read_text().strip()
    app = create_app(Api(int(env['SLSKD_PORT']), key, '/api/v0'), Store(Path(env['STATE_DIRECTORY'])), Path(env['BATCH_ROOT']))
    if env.get('LISTEN_PID') == str(os.getpid()) and env.get('LISTEN_FDS') == '1':
        listener = socket.socket(fileno=3)
        if listener.family != socket.AF_UNIX:
            raise RuntimeError('A private Unix socket is required')
        serve(app, sockets=[listener], threads=8)
    else:
        serve(app, unix_socket=env['BOOKORBIT_SOULSEEK_SOCKET'], unix_socket_perms='600', threads=8)
