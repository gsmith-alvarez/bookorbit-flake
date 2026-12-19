"""Use BookOrbit's request-upload contract, never direct library writes."""

import secrets
import time

from api import Problem


ELIGIBLE = ('approved', 'searching', 'failed')


def requests(api):
    result = []
    for status in ELIGIBLE:
        page = 1
        while True:
            rows = api.get(f'/admin/book-requests?status={status}&limit=100&page={page}')
            result.extend({k: r[k] for k in ('id', 'title', 'authors', 'mediaKind', 'preferredFormats', 'status', 'targetLibraryId')}
                          for r in rows['items'] if r['mediaKind'] in ('ebook', 'audiobook'))
            if not rows['items'] or page * 100 >= rows['total']:
                break
            page += 1
    return result


def eligible(api, request_id):
    row = next((r for r in requests(api) if r['id'] == request_id), None)
    if not row:
        raise Problem('The request is no longer available. Refresh the request list.', 409)
    if not row['targetLibraryId']:
        raise Problem('Choose a destination library in BookOrbit first.')
    return row


def plan(api, request_id, files):
    paths = [{'path': f['name'], 'sizeBytes': f['size']} for f in files]
    result = api.post(f'/admin/book-requests/{request_id}/upload/plan', {'files': paths})
    if (result['status'] != 'ready' or len(result['files']) != len(paths)
            or any(f['role'] != 'content' or f['unitIndex'] != result['selectedUnitIndex']
                   or f['path'] != p['path'] or f['sizeBytes'] != p['sizeBytes']
                   for f, p in zip(result['files'], paths))):
        raise Problem(f'BookOrbit did not accept these files as one complete book ({result["status"]}).')
    return paths


def send_file(api, target, stream, progress):
    session = api.post('/uploads', {
        'filename': target['path'], 'sizeBytes': target['sizeBytes'],
        'idempotencyKey': f'soulseek-request-file-{target["id"]}',
        'target': {'kind': 'book_request', 'requestFileId': target['id']},
    })
    endpoint = f'/uploads/{session["id"]}'
    stream.seek(session['receivedBytes'])
    while session['status'] == 'receiving' and session['receivedBytes'] < target['sizeBytes']:
        offset = session['receivedBytes']
        length = min(session['chunkSizeBytes'], target['sizeBytes'] - offset)
        chunk = stream.read(length)
        if not length or len(chunk) != length:
            raise Problem('The completed file changed during upload.')
        boundary = secrets.token_hex(24)
        body = (f'--{boundary}\r\nContent-Disposition: form-data; name="chunk"; filename="chunk"\r\n'
                'Content-Type: application/octet-stream\r\n\r\n').encode() + chunk + f'\r\n--{boundary}--\r\n'.encode()
        session = api.send('POST', endpoint + '/chunks', body, {
            'Content-Type': f'multipart/form-data; boundary={boundary}', 'Upload-Offset': str(offset),
        })
        if session['receivedBytes'] != offset + length:
            raise Problem('BookOrbit reported an unexpected upload offset.')
        progress(session['receivedBytes'])
    if session['status'] == 'receiving':
        session = api.post(endpoint + '/complete')
    for _ in range(60):
        if session['status'] != 'processing':
            break
        time.sleep(1)
        session = api.get(endpoint)
    if session['status'] != 'completed':
        raise Problem('BookOrbit could not complete the upload. Review the request before retrying.')


def upload(api, request_id, files, open_file, download_id, on_started, progress):
    endpoint = f'/admin/book-requests/{request_id}/upload'
    if download_id is None:
        paths = plan(api, request_id, files)
        manifest = api.post(endpoint, {'files': paths})['upload']
        on_started(manifest['downloadId'])
    else:
        manifest = api.get(endpoint)['upload']
        if not manifest or manifest['downloadId'] != download_id:
            raise Problem('The original upload is no longer active. Check BookOrbit before continuing.')
    entries = {f['name']: f for f in files}
    if (len(manifest['files']) != len(files) or
            {(f['path'], f['sizeBytes']) for f in manifest['files']} != {(f['name'], f['size']) for f in files}):
        raise Problem('Upload manifest changed. Nothing else was sent.')
    sent = 0
    for target in manifest['files']:
        if target['status'] != 'received':
            with open_file(entries[target['path']]) as stream:
                send_file(api, target, stream, lambda amount: progress(sent + amount))
        sent += target['sizeBytes']
        progress(sent)
