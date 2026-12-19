"""Private BookOrbit request companion. No downloads until explicit confirmation."""

import json
import logging
import os
import re
import secrets
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

from flask import Flask, g, request
from waitress import serve

import bookorbit
import slskd
from api import Api, Problem


def public_job(job):
    return {k: job[k] for k in ('id', 'requestId', 'title', 'peer', 'state', 'total', 'received', 'message')}


class Jobs:
    def __init__(self, state, root, client):
        self.root = root
        self.client = client
        self.state = state
        self.lock = threading.RLock()
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.jobs = {}
        for path in state.glob('*.json'):
            job = json.loads(path.read_text())
            if job['state'] == 'uploading':
                job.update(state='failed', message='Upload interrupted. Check BookOrbit or resume.')
            self.jobs[job['id']] = job

    def save(self, job, **changes):
        with self.lock:
            job.update(changes)
            path = self.state / (job['id'] + '.json')
            tmp = path.with_suffix('.tmp')
            tmp.write_text(json.dumps(job))
            tmp.replace(path)
            self.jobs[job['id']] = job

    def find(self, owner, job_id):
        job = self.jobs.get(job_id)
        if not job or job['owner'] != owner:
            raise Problem('Transfer not found.', 404)
        return job

    def queue(self, owner, row, candidate):
        job = dict(id=str(uuid4()), owner=owner, requestId=row['id'], title=row['title'],
                   peer=candidate['peer'], candidate=candidate, state='downloading',
                   targetLibraryId=row['targetLibraryId'], mediaKind=row['mediaKind'],
                   total=sum(f['size'] for f in candidate['files']), received=0, message='', downloadId=None)
        with self.lock:
            if any(j['requestId'] == row['id'] and j['state'] != 'sent' for j in self.jobs.values()):
                raise Problem('A transfer for this request already exists. Check it before queuing another.', 409)
            self.save(job)
            try:
                slskd.enqueue(self.client, job['id'], candidate)
            except Problem as exc:
                self.save(job, state='blocked', message=str(exc))
                raise
        return public_job(job)

    def listing(self, owner):
        with self.lock:
            rows = [j for j in self.jobs.values() if j['owner'] == owner]
        for job in rows:
            if job['state'] != 'downloading':
                continue
            try:
                state, amount = slskd.status(self.client, job['id'], job['candidate'])
            except Problem as exc:
                state = 'blocked' if exc.status == 409 else 'downloading'
                amount, message = job['received'], str(exc)
            else:
                message = ''
            with self.lock:
                changed = (state, amount, message) != (job['state'], job['received'], job['message'])
                if changed and job['id'] in self.jobs and job['state'] == 'downloading':
                    self.save(job, state=state, received=amount, message=message)
        with self.lock:
            return [public_job(j) for j in rows if j['id'] in self.jobs]

    def start(self, owner, job_id, api):
        with self.lock:
            job = self.find(owner, job_id)
            if job['state'] not in ('ready', 'failed'):
                raise Problem('The download is not ready to send.', 409)
            self.save(job, state='uploading', received=0, message='')
            self.pool.submit(self.upload, job, api)

    def upload(self, job, api):
        def source(entry):
            return slskd.open_file(self.root, job['id'], entry)

        def progress(amount):
            with self.lock:
                job['received'] = amount

        try:
            files = job['candidate']['files']
            if job['downloadId'] is None:
                row = bookorbit.eligible(api, job['requestId'])
                if any(job[k] != row[k] for k in ('title', 'mediaKind', 'targetLibraryId')):
                    raise Problem('The request or its destination changed. Review it in BookOrbit.', 409)
            # Check the whole batch before claiming the request, then open each
            # file afresh with the same constraints while streaming it.
            for entry in files:
                with source(entry):
                    pass
            bookorbit.upload(api, job['requestId'], files, source, job['downloadId'],
                             lambda number: self.save(job, downloadId=number), progress)
        except Problem as exc:
            self.save(job, state='failed', message=str(exc))
        except OSError:
            self.save(job, state='failed', message='Cannot read the selected batch. Check filenames and mount permissions.')
        except (KeyError, TypeError, ValueError) as exc:
            logging.error('Upload response error: %s', type(exc).__name__)
            self.save(job, state='failed', message='Unexpected upload response. Check the request in BookOrbit.')
        else:
            self.save(job, state='sent', message='Delivered to BookOrbit. Check Requests for the import result.')

    def dismiss(self, owner, job_id):
        with self.lock:
            job = self.find(owner, job_id)
            if job['state'] == 'uploading':
                raise Problem('Wait for the active upload to finish.', 409)
            (self.state / (job_id + '.json')).unlink()
            del self.jobs[job_id]


def create_app(book_port, client, state, root):
    app = Flask(__name__)
    app.config['MAX_CONTENT_LENGTH'] = 4096
    jobs = Jobs(state, root, client)
    choices = {}
    choices_lock = threading.Lock()

    @app.after_request
    def headers(response):
        response.headers.update({
            'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
            'Content-Security-Policy': "default-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'; object-src 'none'",
            'Referrer-Policy': 'no-referrer',
        })
        return response

    @app.errorhandler(Problem)
    def error(exc):
        return {'error': str(exc)}, exc.status

    @app.before_request
    def authorize():
        if not request.path.startswith('/api/'):
            return
        auth = request.headers.get('Authorization', '')
        if not re.fullmatch(r'Bearer bok_[a-zA-Z0-9_-]{49}', auth):
            raise Problem('Enter a BookOrbit API key.', 401)
        g.api = Api(book_port, auth[7:], '/api/v1')
        user = g.api.get('/auth/me')
        if user['authenticationMethod'] != 'api_key' or 'manage_book_requests' not in user['permissions']:
            raise Problem('Use a scoped key with Manage book requests, not an administrator key.', 403)
        g.owner = user['id']
        if request.method == 'POST':
            g.data = request.get_json(silent=True)
            if not isinstance(g.data, dict):
                raise Problem('Expected a JSON object.')

    @app.get('/')
    def home():
        return app.send_static_file('index.html')

    @app.get('/health')
    def health():
        return {'status': 'ok'}

    @app.get('/api/requests')
    def requests():
        return {'requests': bookorbit.requests(g.api), 'jobs': jobs.listing(g.owner)}

    @app.post('/api/search')
    def search():
        query = g.data.get('query')
        if not isinstance(query, str) or not 3 <= len(query.strip()) <= 250 or not query.isprintable():
            raise Problem('Enter 3–250 printable characters.')
        row = bookorbit.eligible(g.api, g.data.get('requestId'))
        results = slskd.search(client, query.strip(), row['mediaKind'])
        options = {secrets.token_urlsafe(18): c for c in results}
        with choices_lock:
            now = time.monotonic()
            for owner in list(choices):
                if choices[owner][0] <= now:
                    del choices[owner]
            choices[g.owner] = (now + 600, row, options)
        return {'results': [dict(id=i, peer=c['peer'], title=c['title'], files=[
            {'name': f['name'], 'size': f['size']} for f in c['files']]) for i, c in options.items()]}

    @app.post('/api/queue')
    def queue():
        with choices_lock:
            expiry, row, options = choices.get(g.owner, (0, None, {}))
            candidate = options.pop(str(g.data.get('id')), None)
        if not candidate or time.monotonic() >= expiry:
            raise Problem('Selection expired. Search again.', 409)
        current = bookorbit.eligible(g.api, row['id'])
        if any(row[k] != current[k] for k in ('title', 'mediaKind', 'targetLibraryId')):
            raise Problem('Request changed. Refresh before choosing a release.', 409)
        bookorbit.plan(g.api, row['id'], candidate['files'])
        return {'job': jobs.queue(g.owner, row, candidate)}

    @app.get('/api/jobs')
    def listing():
        return {'jobs': jobs.listing(g.owner)}

    @app.post('/api/jobs/<job_id>/upload')
    def upload(job_id):
        jobs.start(g.owner, job_id, g.api)
        return {}, 202

    @app.post('/api/jobs/<job_id>/dismiss')
    def dismiss(job_id):
        jobs.dismiss(g.owner, job_id)
        return {}

    return app


if __name__ == '__main__':
    key = (Path(os.environ['CREDENTIALS_DIRECTORY']) / 'slskd').read_text().strip()
    if not key or not key.isprintable():
        raise SystemExit('A single slskd API key is required')
    slsk = Api(int(os.environ['SLSKD_PORT']), key, '/api/v0')
    app = create_app(int(os.environ['BOOKORBIT_PORT']), slsk, Path(os.environ['STATE_DIRECTORY']),
                     Path(os.environ['BATCH_ROOT']))
    serve(app, host='127.0.0.1', port=int(os.environ['PORT']), threads=6, max_request_body_size=4096)
