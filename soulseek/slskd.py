"""Soulseek results and explicit, per-request slskd 0.26.2 batches."""

import os
import re
import stat
import time
from uuid import UUID, uuid4

from api import Problem

FORMATS = {'ebook': {'epub', 'pdf', 'azw3', 'mobi', 'cbz', 'djvu'},
           'audiobook': {'mp3', 'm4b', 'm4a', 'flac', 'ogg', 'opus'}}
BATCHES = '/transfers/downloads/batches'


def candidates(responses, medium):
    groups = {}
    for peer in sorted(responses, key=lambda p: (not p.get('hasFreeUploadSlot'), p.get('queueLength', 0))):
        username = peer.get('username')
        if not username:
            continue
        for file in peer.get('files', []):
            path = file.get('filename', '')
            size = file.get('size')
            parts = re.split(r'[\\/]', path)
            name = parts[-1]
            ext = name.rpartition('.')[2].lower()
            if (file.get('isLocked') or not isinstance(size, int) or size <= 0
                    or ext not in FORMATS[medium] or '.' not in name or name.startswith('.')
                    or len(name.encode()) > 255 or len(path) > 2048
                    or any(p in ('', '.', '..') for p in parts) or not path.isprintable()):
                continue
            # A set is always from one peer, one folder and one format. Never
            # combine neighboring editions, nor assume several M4Bs are parts.
            grouped = medium == 'audiobook' and ext != 'm4b' and len(parts) > 1
            key = (username, tuple(parts[:-1] if grouped else parts), ext)
            group = groups.setdefault(key, {'peer': username, 'title': parts[-2] if grouped else name, 'files': {}})
            group['files'][path] = {'name': name, 'filename': path, 'size': size}
    results = []
    for group in groups.values():
        files = list(group['files'].values())
        if (len(files) > 500 or sum(f['size'] for f in files) > 16 * 1024**3
                or len({f['name'].casefold() for f in files}) != len(files)):
            continue
        files.sort(key=lambda f: [int(x) if x.isdecimal() else x.casefold() for x in re.split(r'(\d+)', f['name'])])
        results.append({**group, 'files': files})
        if len(results) == 100:
            break
    return results


def search(api, query, medium):
    sid = str(uuid4())
    # slskd 0.26.2 passes this directly to Soulseek.NET in milliseconds.
    api.post('/searches', {'id': sid, 'searchText': query, 'searchTimeout': 5000,
                           'responseLimit': 100, 'fileLimit': 3000, 'filterResponses': True})
    # The idle timeout resets on each response. Stop only our own search
    # at the wall-clock limit; slskd persists files after the final state.
    for elapsed in range(1, 16):
        time.sleep(1)
        result = api.get(f'/searches/{sid}?includeResponses=true')
        if result['isComplete']:
            if 'errored' in result['state'].lower():
                raise Problem('slskd could not complete the search.', 502)
            if result['responses'] or not result['responseCount']:
                return candidates(result['responses'], medium)
        elif elapsed == 12:
            api.send('PUT', f'/searches/{sid}')
    raise Problem('slskd did not finalize search results in time.', 504)


def enqueue(api, batch_id, candidate):
    response = api.post(BATCHES, {
        'id': batch_id, 'username': candidate['peer'],
        'options': {'destination': f'bookorbit/{batch_id}'},
        'files': [{'filename': f['filename'], 'size': f['size']} for f in candidate['files']],
    })
    if response.get('failures'):
        raise Problem('slskd rejected one or more files. Check the batch in slskd; partial batches cannot be imported.')
    check_batch(response['batch'], batch_id, candidate)


def check_batch(batch, batch_id, candidate):
    transfers = batch['transfers'] or []
    expected = {(f['filename'], f['size']) for f in candidate['files']}
    if (batch['id'] != batch_id or batch['username'] != candidate['peer']
            or (batch.get('options') or {}).get('destination') != f'bookorbit/{batch_id}'
            or len(transfers) != len(expected)
            or {(t['filename'], t['size']) for t in transfers} != expected
            or any(t['batchId'] != batch_id or t['username'] != candidate['peer'] or t.get('removed') for t in transfers)):
        raise Problem('The slskd batch does not match this selection. Import blocked.', 409)
    complete = True
    received = 0
    for t in transfers:
        flags = set(t['state'].lower().replace(' ', '').split(','))
        if 'completed' in flags and 'succeeded' not in flags:
            raise Problem('A transfer failed or was cancelled. Check slskd before choosing another release.', 409)
        complete &= 'succeeded' in flags and 'completed' in flags and t['bytesTransferred'] == t['size']
        received += t['bytesTransferred']
    return ('ready' if complete else 'downloading'), received


def status(api, batch_id, candidate):
    return check_batch(api.get(f'{BATCHES}/{batch_id}'), batch_id, candidate)


def open_file(root, batch_id, entry):
    # Pin every directory component; never follow peer-controlled symlinks,
    # scan the shared music tree or trust a path supplied by a browser.
    name = entry['name']
    if str(UUID(batch_id)) != batch_id or '/' in name or '\\' in name or name in ('', '.', '..'):
        raise Problem('Invalid batch or file name.')
    flags = os.O_NOFOLLOW | os.O_DIRECTORY | os.O_RDONLY
    parent = os.open(root, flags)
    try:
        folder = os.open(batch_id, flags, dir_fd=parent)
        try:
            fd = os.open(name, os.O_NOFOLLOW | os.O_NONBLOCK | os.O_RDONLY, dir_fd=folder)
        finally:
            os.close(folder)
    finally:
        os.close(parent)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != entry['size']:
        os.close(fd)
        raise Problem('The completed file is missing, linked or has the wrong size.')
    return os.fdopen(fd, 'rb')
