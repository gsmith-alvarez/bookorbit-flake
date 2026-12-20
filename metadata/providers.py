"""BookOrbit provider records. Never silently fall back to a different edition on refresh."""

from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, suppress
from http.client import HTTPSConnection, HTTPException
import json
import os
from pathlib import Path
import re
from tempfile import NamedTemporaryFile
from threading import Event, Lock
from time import monotonic, time
from urllib.parse import quote, urlencode

MIN_TIMEOUT = 0.05
_MISSING = object()


class SourceError(Exception):
    def __init__(self, status=502, retry_after=None):
        self.status = status
        self.retry_after = retry_after


def _copy_error(error):
    if isinstance(error, SourceError):
        return SourceError(error.status, error.retry_after)
    return error


class TTLCache:
    def __init__(self, maxsize, ttl):
        self._maxsize = maxsize
        self._ttl = ttl
        self._entries = OrderedDict()
        self._lock = Lock()

    def get(self, key, default=None):
        with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                return default
            expires, value = entry
            if monotonic() >= expires:
                del self._entries[key]
                return default
            self._entries.move_to_end(key)
            return value

    def set(self, key, value):
        if self._maxsize <= 0:
            return
        with self._lock:
            if key in self._entries:
                self._entries.move_to_end(key)
            self._entries[key] = (monotonic() + self._ttl, value)
            while len(self._entries) > self._maxsize:
                self._entries.popitem(last=False)

    def clear(self):
        with self._lock:
            self._entries.clear()

    def __len__(self):
        with self._lock:
            return len(self._entries)


class _Call:
    __slots__ = ('event', 'value', 'error')

    def __init__(self):
        self.event = Event()
        self.value = None
        self.error = None


def _wait_call(call, deadline):
    if deadline is None:
        call.event.wait()
        return
    remaining = deadline - monotonic()
    if remaining <= MIN_TIMEOUT:
        raise SourceError(504)
    if not call.event.wait(remaining):
        raise SourceError(504)


class Singleflight:
    def __init__(self):
        self._lock = Lock()
        self._flights = {}

    def do(self, key, fn, *, deadline=None):
        with self._lock:
            call = self._flights.get(key)
            if call is None:
                call = _Call()
                self._flights[key] = call
                leader = True
            else:
                leader = False
        if leader:
            try:
                call.value = fn()
            except BaseException as error:
                call.error = error
                raise
            finally:
                with self._lock:
                    self._flights.pop(key, None)
                call.event.set()
            return call.value
        _wait_call(call, deadline)
        if call.error is not None:
            raise _copy_error(call.error)
        return call.value

    def do_batch(self, keys, fn, *, deadline=None):
        if not keys:
            return {}
        wait_calls = {}
        mine = []
        own_call = _Call()
        with self._lock:
            for key in keys:
                existing = self._flights.get(key)
                if existing is not None:
                    wait_calls[key] = existing
                else:
                    self._flights[key] = own_call
                    mine.append(key)
        if mine:
            try:
                own_call.value = fn(mine)
            except BaseException as error:
                own_call.error = error
                raise
            finally:
                with self._lock:
                    for key in mine:
                        self._flights.pop(key, None)
                own_call.event.set()
        seen = set()
        for call in wait_calls.values():
            if id(call) in seen:
                continue
            seen.add(id(call))
            _wait_call(call, deadline)
            if call.error is not None:
                raise _copy_error(call.error)
        combined = {}
        if mine:
            combined.update(own_call.value)
        for key, call in wait_calls.items():
            combined[key] = call.value[key]
        return combined


def _cached_fetch(cache, flight, key, loader, deadline=None):
    hit = cache.get(key, _MISSING)
    if hit is not _MISSING:
        return hit

    def run():
        cached = cache.get(key, _MISSING)
        if cached is not _MISSING:
            return cached
        value = loader()
        cache.set(key, value)
        return value

    return flight.do(key, run, deadline=deadline)


def get(host, path, *, timeout=5.0, deadline=None, **params):
    if deadline is not None:
        remaining = deadline - monotonic()
        if remaining <= MIN_TIMEOUT:
            raise SourceError(504)
        timeout = min(timeout, remaining)
    if params:
        path += '?' + urlencode(params)
    try:
        with closing(HTTPSConnection(host, timeout=timeout)) as conn:
            conn.request('GET', path, headers={
                'Accept': 'application/json',
                'User-Agent': 'bookorbit-metadata/1.0 (https://github.com/gsmith-alvarez/bookorbit-flake)',
            })
            response = conn.getresponse()
            if response.status == 404:
                return None
            if response.status in (429, 503):
                retry = response.getheader('Retry-After', '30')
                raise SourceError(429, int(retry) if re.fullmatch('[0-9]{1,5}', retry) else 30)
            if response.status != 200:
                raise SourceError()
            data = response.read(8 * 1024 * 1024 + 1)
            if len(data) > 8 * 1024 * 1024:
                raise SourceError()
            result = json.loads(data)
            if not isinstance(result, dict):
                raise SourceError()
            return result
    except TimeoutError as error:
        raise SourceError(504 if deadline is not None else 502) from error
    except (OSError, HTTPException, ValueError) as error:
        raise SourceError() from error


def isbn13(value):
    raw = re.sub(r'[\s-]', '', value or '').upper()
    if re.fullmatch(r'[0-9]{9}[0-9X]', raw):
        if sum((10 - i) * (10 if digit == 'X' else int(digit)) for i, digit in enumerate(raw)) % 11:
            return None
        prefix = '978' + raw[:9]
    elif re.fullmatch(r'97[89][0-9]{10}', raw):
        prefix = raw[:12]
    else:
        return None
    check = -sum(int(digit) * (1 if i % 2 == 0 else 3) for i, digit in enumerate(prefix)) % 10
    canonical = prefix + str(check)
    return canonical if len(raw) == 10 or canonical == raw else None


def edition(numbers, requested):
    valid = [code for value in numbers if (code := isbn13(value))]
    if requested:
        return requested if requested in valid else None
    return valid[0] if valid else None


AUDIO = 'meta.audiosilo.app'
SLUG = re.compile(r'[\w-]{1,230}')


def recordings(work, recording_id=None, isbn=None):
    for track in work.get('recordings') or []:
        if not SLUG.fullmatch(track['id']) or (recording_id and track['id'] != recording_id):
            continue
        code = edition(track.get('isbn') or [], isbn)
        if isbn and not code:
            continue
        date = track.get('release_date') or ''
        yield dict(providerId=f"{work['id']}:{track['id']}:{code or ''}", mediaType='audiobook',
                   title=work['title'], subtitle=work.get('subtitle'),
                   authors=[p['name'] for p in work.get('authors') or []],
                   narrators=[p['name'] for p in track.get('narrators') or []],
                   series=[dict(series=s['name'], sequence=str(s.get('position') or '')) for s in work.get('series') or []],
                   duration=(track.get('runtime_min') or 0) * 60, publisher=track.get('publisher'),
                   languageCode=track.get('language') or work.get('language'), publishedYear=date[:4],
                   publishedDate=date, cover=track.get('cover_url'), isbn13=code,
                   url='https://meta.audiosilo.app/works/' + quote(work['id'], safe=''))


_audio_cache = TTLCache(maxsize=512, ttl=3600)
_audio_flight = Singleflight()


def _audio_work(work_id, deadline=None):
    def fetch():
        return get(AUDIO, '/api/v1/works/' + quote(work_id, safe=''), deadline=deadline)
    return _cached_fetch(_audio_cache, _audio_flight, work_id, fetch, deadline=deadline)


def audio(query, author, isbn, limit, lookup, deadline=None):
    recording_id = None
    if lookup:
        work_id, recording_id = lookup
        hits = [{'id': work_id}]
    elif isbn:
        found = get(AUDIO, '/api/v1/lookup', deadline=deadline, isbn=isbn)
        if not found:
            return []
        hits, recording_id = [found['work']], found['recording_id']
    else:
        result = get(AUDIO, '/api/v1/works/search', deadline=deadline, q=query, limit=min(limit, 3))
        hits = result['results']
        if author:
            hits.sort(key=lambda hit: not any(author.casefold() in p['name'].casefold() for p in hit.get('authors') or []))
    valid_ids = [hit['id'] for hit in hits[:3] if SLUG.fullmatch(hit['id'])]
    if not valid_ids:
        return []
    if len(valid_ids) == 1:
        works = [_audio_work(valid_ids[0], deadline=deadline)]
    else:
        with ThreadPoolExecutor(max_workers=min(3, len(valid_ids))) as pool:
            works = list(pool.map(lambda work_id: _audio_work(work_id, deadline=deadline), valid_ids))
    matches = []
    for work_id, work in zip(valid_ids, works):
        if work and work.get('id') == work_id:
            matches.extend(recordings(work, recording_id, isbn))
        if len(matches) >= limit:
            break
    return matches[:limit]


BOOK_TYPES = ('book', 'monograph', 'edited-book', 'reference-book', 'book-set')
DOI = re.compile(r'10\.[0-9]{4,9}/[^\s|,?#]{1,450}', re.I)


def publication(item, isbn):
    doi = item.get('DOI', '').lower()
    if not DOI.fullmatch(doi) or item.get('type') not in BOOK_TYPES or not item.get('title'):
        return None
    electronic = [v['value'] for v in item.get('isbn-type', []) if v.get('type') == 'electronic']
    code = edition(electronic + item.get('ISBN', []), isbn)
    if isbn and not code:
        return None
    authors = [' '.join(filter(None, [p.get('given'), p.get('family')])) or p.get('name') for p in item.get('author', [])]
    parts = item.get('published', {}).get('date-parts', [[]])[0]
    subtitle = ' '.join(item.get('subtitle', []))
    number = item.get('edition-number')
    if number and number != '0' and 'edition' not in subtitle.lower():
        subtitle = f'{subtitle} — Edition {number}' if subtitle else f'Edition {number}'
    return dict(providerId=f"{doi}|{code or ''}", mediaType='book', title=item['title'][0], subtitle=subtitle,
                authors=[name for name in authors if name], publisher=item.get('publisher'), isbn13=code,
                publishedYear=parts[0] if parts else None, languageCode=item.get('language'),
                url='https://doi.org/' + quote(doi, safe='/'))


_crossref_cache = TTLCache(maxsize=512, ttl=3600)
_crossref_flight = Singleflight()


def _crossref_doi(doi, deadline=None):
    key = doi.lower()

    def fetch():
        return get('api.crossref.org', '/works/' + quote(key, safe=''), deadline=deadline)

    return _cached_fetch(_crossref_cache, _crossref_flight, key, fetch, deadline=deadline)


def crossref(query, author, isbn, limit, lookup, deadline=None):
    doi = lookup or re.sub(r'^(?:https?://(?:dx\.)?doi\.org/|doi:\s*)', '', query, flags=re.I)
    if DOI.fullmatch(doi):
        data = _crossref_doi(doi, deadline=deadline)
        message = data.get('message') if data else None
        items = [message] if isinstance(message, dict) and message.get('DOI', '').lower() == doi.lower() else []
    else:
        filters = ['type:' + kind for kind in BOOK_TYPES]
        params = {}
        if isbn:
            filters.append('isbn:' + isbn)
        else:
            params['query.title'] = query
            if author:
                params['query.author'] = author
        data = get('api.crossref.org', '/works', deadline=deadline, filter=','.join(filters), rows=limit, **params)
        items = data['message']['items']
    return [record for item in items if (record := publication(item, isbn))]


_openalex_cache = TTLCache(maxsize=1024, ttl=86400)
_openalex_flight = Singleflight()


def subjects(records, deadline=None):
    # One batch, keyed strictly by DOI, not by title or result position.
    by_doi = {}
    for record in records:
        doi = record['providerId'].split('|')[0].lower()
        by_doi.setdefault(doi, []).append(record)
    missing = []
    for doi, group in by_doi.items():
        cached = _openalex_cache.get(doi, _MISSING)
        if cached is not _MISSING:
            if cached:
                for record in group:
                    record['genres'] = list(cached)
        else:
            missing.append(doi)
    if not missing:
        return

    def fetch_batch(dois):
        result = get('api.openalex.org', '/works', deadline=deadline,
                     filter='doi:' + '|'.join(dois), select='doi,primary_topic')
        if not result or not isinstance(result.get('results'), list):
            raise SourceError()
        fetched = {doi: [] for doi in dois}
        for work in result['results']:
            doi = (work.get('doi') or '').lower().removeprefix('https://doi.org/')
            topic = work.get('primary_topic')
            if doi in fetched and topic:
                levels = [topic.get('field'), topic.get('subfield'), topic]
                fetched[doi] = list(dict.fromkeys(
                    v['display_name'] for v in levels if v and v.get('display_name')
                ))
        for doi, genres in fetched.items():
            _openalex_cache.set(doi, genres)
        return fetched

    fetched = _openalex_flight.do_batch(missing, fetch_batch, deadline=deadline)
    for doi, genres in fetched.items():
        if genres:
            for record in by_doi[doi]:
                record['genres'] = list(genres)


STAX_FIELDS = ('book_state,authors,digital_isbn_13,print_isbn_13,print_softcover_isbn_13,'
               'assignable_isbn_13,book_subjects,publish_date')
STAX_TTL = 86400
STAX_RETRY_DELAY = 600
_catalogue = []
_expires = 0.0
_catalogue_path = None
_catalogue_sig = None
_lock = Lock()


def _fetch_openstax(deadline=None):
    timeout = 30.0 if deadline is None else 5.0
    books = []
    for offset in range(0, 2000, 100):
        page = get('openstax.org', '/apps/cms/api/v2/pages/', timeout=timeout, deadline=deadline,
                   type='books.Book', fields=STAX_FIELDS, limit=100, offset=offset, order='id')
        if not page or not page.get('items'):
            raise SourceError()
        meta = page.get('meta')
        if not isinstance(meta, dict) or not isinstance(meta.get('total_count'), int):
            raise SourceError()
        books.extend(b for b in page['items'] if b.get('book_state') == 'live')
        if offset + len(page['items']) >= meta['total_count']:
            break
    else:
        raise SourceError()
    if not books:
        raise SourceError()
    return books


def _write_catalogue_atomic(target, books):
    target = Path(target)
    if not target.parent.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = None
    try:
        with NamedTemporaryFile(mode='w', encoding='utf-8', dir=target.parent,
                                prefix=f'.{target.name}.', suffix='.tmp', delete=False) as tmp:
            tmp_path = Path(tmp.name)
            os.fchmod(tmp.fileno(), 0o644)
            json.dump(books, tmp)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.replace(tmp_path, target)
        tmp_path = None
        return target.stat()
    finally:
        if tmp_path is not None:
            with suppress(OSError):
                tmp_path.unlink()


def _load_catalogue_file(target):
    with open(target, encoding='utf-8') as handle:
        data = json.load(handle)
    if not isinstance(data, list) or not data or not all(isinstance(item, dict) for item in data):
        raise ValueError('Invalid OpenStax catalogue payload')
    return data


def refresh_openstax(target, *, deadline=None):
    books = _fetch_openstax(deadline=deadline)
    _write_catalogue_atomic(Path(target), books)
    return books


def catalogue(deadline=None):
    global _catalogue, _expires, _catalogue_path, _catalogue_sig
    configured = os.environ.get('OPENSTAX_CATALOGUE')
    target = Path(configured) if configured else None
    with _lock:
        if target != _catalogue_path:
            _catalogue_path = target
            _catalogue_sig = None
            _catalogue = []
            _expires = 0.0
        if target is not None:
            try:
                stat = target.stat()
            except OSError:
                stat = None
            if stat is not None:
                sig = (stat.st_mtime_ns, stat.st_size, stat.st_ino)
                if sig != _catalogue_sig:
                    try:
                        loaded = _load_catalogue_file(target)
                    except (OSError, ValueError):
                        pass
                    else:
                        _catalogue = loaded
                        _catalogue_sig = sig
                        age = max(0.0, time() - stat.st_mtime)
                        _expires = monotonic() + max(0.0, STAX_TTL - age)
        if _catalogue and monotonic() < _expires:
            return _catalogue
        try:
            books = _fetch_openstax(deadline=deadline)
        except SourceError:
            if not _catalogue:
                raise
            _expires = monotonic() + STAX_RETRY_DELAY
            return _catalogue
        _catalogue, _expires = books, monotonic() + STAX_TTL
        if target is not None:
            with suppress(OSError):
                new_stat = _write_catalogue_atomic(target, books)
                _catalogue_sig = (new_stat.st_mtime_ns, new_stat.st_size, new_stat.st_ino)
        return books


def textbook(book, isbn):
    code = edition([book.get(field) for field in ('digital_isbn_13', 'print_isbn_13', 'print_softcover_isbn_13', 'assignable_isbn_13')], isbn)
    if isbn and not code:
        return None
    date = book.get('publish_date') or ''
    return dict(providerId=f"{book['id']}:{code or ''}", mediaType='book', title=book['title'],
                authors=[a['value']['name'] for a in book.get('authors') or [] if a['type'] == 'author' and a['value'].get('name')],
                publisher='OpenStax', isbn13=code, genres=[s['subject_name'] for s in book.get('book_subjects') or []],
                languageCode=book['meta']['locale'], publishedYear=date[:4], publishedDate=date, url=book['meta']['html_url'])


def openstax(query, author, isbn, limit, lookup, deadline=None):
    terms = set(re.findall(r'\w+', (query + ' ' + author).casefold()))
    matches = []
    for book in catalogue(deadline=deadline):
        if lookup and str(book['id']) != lookup:
            continue
        record = textbook(book, isbn)
        if not record:
            continue
        if not (lookup or isbn):
            text = ' '.join([record['title'], *record['authors'], 'OpenStax']).casefold()
            if not terms or not terms.issubset(re.findall(r'\w+', text)):
                continue
        matches.append(record)
    matches.sort(key=lambda row: row['title'].casefold() != query.casefold())
    return matches[:limit]
