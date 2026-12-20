"""Soulseek results and explicit, per-request slskd 0.26.2 batches."""

import os
import re
import stat
import time
from urllib.parse import quote
from uuid import UUID, uuid4

from api import Problem

FORMATS = {'ebook': {'epub', 'pdf', 'azw3', 'mobi', 'cbz', 'djvu'},
           'audiobook': {'mp3', 'm4b', 'm4a', 'flac', 'ogg', 'opus'}}
BATCHES = '/transfers/downloads/batches'
PARTIAL = re.compile(r'(?<![^\W_])(?:incomplete|partial|unfinished|sample|preview|excerpt|'
                     r'(?:cd|disc|disk|part|pt)[\W_]*\d+)(?![^\W_])', re.I)
ENGLISH_FOLDER = re.compile(r'(?:english(?: (?:e?books|audiobooks))?|(?:e?books|audiobooks) in english)', re.I)


def complete_audio(files):
    # Search responses can be just the matching tracks, not a directory listing.
    # Leave ambiguous sets selectable by hand; don't assume they form a book.
    if len(files) == 1:
        stem = files[0]['name'].rsplit('.', 1)[0]
        return not re.search(r'^(?:\d{1,3}(?!\d))|(?:chapter|track|ch)[\W_]*\d+|\d+\s+of\s+\d+', stem, re.I)
    prefix = None
    for index, entry in enumerate(files):
        stem = entry['name'].rsplit('.', 1)[0].casefold()
        # A consecutive prefix alone cannot establish that the last track was returned.
        match = re.fullmatch(r'(.*?)(\d+)[\W_]+of[\W_]+(\d+)', stem)
        if not match or int(match[3]) != len(files):
            return False
        number = int(match[2])
        if not index:
            prefix, start = match[1], number
        if prefix != match[1] or start != 1 or number != start + index:
            return False
    return True


def candidates(responses, medium):
    groups = {}
    audio_folders = {}
    for peer in sorted(responses, key=lambda p: (not p.get('hasFreeUploadSlot'), p.get('queueLength', 0))):
        username = peer.get('username')
        if not username or username in ('.', '..') or not username.isprintable():
            continue
        available = peer.get('hasFreeUploadSlot') is True and peer.get('queueLength') == 0
        if medium == 'audiobook':
            # Include locked and otherwise unusable siblings when deciding
            # whether a folder is safe for automatic selection.
            for source in ('files', 'lockedFiles'):
                for file in peer.get(source) or ():
                    parts = re.split(r'[\\/]', file.get('filename', ''))
                    if parts[-1].rpartition('.')[2].lower() in FORMATS[medium]:
                        folder = (username, tuple(parts[:-1]))
                        audio_folders[folder] = audio_folders.get(folder, 0) + 1
        for file in peer.get('files', []):
            path = file.get('filename', '')
            size = file.get('size')
            parts = re.split(r'[\\/]', path)
            name = parts[-1]
            ext = name.rpartition('.')[2].lower()
            if (file.get('isLocked') or type(size) is not int or size <= 0
                    or ext not in FORMATS[medium] or '.' not in name or name.startswith('.')
                    or len(path) > 2048 or not path.isprintable() or len(name.encode()) > 255
                    or any(p in ('', '.', '..') for p in parts)):
                continue
            # A set is always from one peer, one folder and one format. Never
            # combine neighboring editions, nor assume several M4Bs are parts.
            grouped = medium == 'audiobook' and ext != 'm4b' and len(parts) > 1
            key = (username, tuple(parts[:-1] if grouped else parts), ext)
            if key not in groups:
                groups[key] = dict(peer=username, title=parts[-2] if grouped else name,
                                   files={}, format=ext, automatic=True, rates=set())
                # An explicitly labelled language directory is evidence, unlike
                # the requested language or a word in a title such as The English Patient.
                if any(ENGLISH_FOLDER.fullmatch(p) for p in parts[:-1]) and not re.search(r'[\[(][a-zA-Z]+[\])]', name):
                    groups[key]['language'] = 'en'
            group = groups[key]
            group['automatic'] &= available and not PARTIAL.search(path)
            group['rates'].add(file.get('bitRate'))
            group['files'][path] = {'name': name, 'filename': path, 'size': size}
    results = []
    for (username, parts, ext), group in groups.items():
        files = list(group['files'].values())
        if (len(files) > 500 or sum(f['size'] for f in files) > 16 * 1024**3
                or len({f['name'].casefold() for f in files}) != len(files)):
            continue
        files.sort(key=lambda f: [int(x) if x.isdecimal() else x.casefold() for x in re.split(r'(\d+)', f['name'])])
        rates = group.pop('rates')
        if medium == 'audiobook':
            if len(rates) == 1:
                rate = rates.pop()
                if type(rate) is int and rate > 0:
                    group['bitrateKbps'] = rate
            folder = parts if ext != 'm4b' and parts[-1] != files[0]['name'] else parts[:-1]
            group['automatic'] &= (audio_folders[username, folder] == len(files) and complete_audio(files))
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
    complete = False
    for elapsed in range(1, 16):
        time.sleep(1)
        if not complete:
            result = api.get(f'/searches/{sid}?includeResponses=false')
            if not result['isComplete']:
                if elapsed == 12:
                    api.send('PUT', f'/searches/{sid}')
                continue
            if 'errored' in result['state'].lower():
                raise Problem('slskd could not complete the search.', 502)
            if not result.get('responseCount'):
                return []
            complete = True
        responses = api.get(f'/searches/{sid}/responses')
        if responses:
            return candidates(responses, medium)
    raise Problem('slskd did not finalize search results in time.', 504)


def submit(api, batch_id, candidate):
    return api.post(BATCHES, {
        'id': batch_id, 'username': candidate['peer'],
        'options': {'destination': f'bookorbit/{batch_id}'},
        'files': [{'filename': f['filename'], 'size': f['size']} for f in candidate['files']],
    })


def enqueue(api, batch_id, candidate):
    response = submit(api, batch_id, candidate)
    if response.get('failures'):
        raise Problem('slskd rejected one or more files. Check the batch in slskd; partial batches cannot be imported.')
    check_batch(response['batch'], batch_id, candidate)


def verified_transfers(batch, batch_id, candidate, *, allow_subset=False):
    transfers = batch['transfers'] or []
    expected = {(f['filename'], f['size']) for f in candidate['files']}
    if (batch['id'] != batch_id or batch['username'] != candidate['peer']
            or (batch.get('options') or {}).get('destination') != f'bookorbit/{batch_id}'
            or (not allow_subset and len(transfers) != len(expected))
            or any(t['batchId'] != batch_id or t['username'] != candidate['peer'] or t.get('removed')
                   or t.get('direction', 'Download') != 'Download' for t in transfers)):
        raise Problem('The slskd batch does not match this selection. Import blocked.', 409)
    actual = {(t['filename'], t['size']) for t in transfers}
    if len(actual) != len(transfers) or not actual <= expected:
        raise Problem('The slskd paths or sizes do not match this selection.', 409)
    return transfers


def transfer_flags(transfer):
    return set(transfer['state'].lower().replace(' ', '').split(','))


def cancellations(batch, batch_id, candidate, *, allow_subset=False):
    # 0.26.2 cancels by transfer UUID alone. Check the entire snapshot before
    # issuing even one DELETE, and never ask slskd to remove a transfer.
    transfers = verified_transfers(batch, batch_id, candidate, allow_subset=allow_subset)
    peer = quote(candidate['peer'], safe='')
    paths = []
    for transfer in transfers:
        if 'completed' in transfer_flags(transfer):
            continue
        identifier = transfer.get('id')
        if not isinstance(identifier, str) or not re.fullmatch(
                r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', identifier):
            raise Problem('Invalid slskd transfer identifier.', 409)
        paths.append(f'/transfers/downloads/{peer}/{identifier}?remove=false')
    return paths


def check_batch(batch, batch_id, candidate):
    transfers = verified_transfers(batch, batch_id, candidate)
    complete = True
    received = 0
    for t in transfers:
        flags = transfer_flags(t)
        if 'completed' in flags and (flags != {'completed', 'succeeded'} or t['bytesTransferred'] != t['size']):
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
