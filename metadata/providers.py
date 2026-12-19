"""BookOrbit provider records. Never silently fall back to a different edition on refresh."""

from contextlib import closing
from http.client import HTTPSConnection, HTTPException
import json
import re
from threading import Lock
from time import monotonic
from urllib.parse import quote, urlencode


class SourceError(Exception):
    def __init__(self, status=502, retry_after=None):
        self.status = status
        self.retry_after = retry_after


def get(host, path, **params):
    if params:
        path += '?' + urlencode(params)
    try:
        with closing(HTTPSConnection(host, timeout=5)) as conn:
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


def audio(query, author, isbn, limit, lookup):
    recording_id = None
    if lookup:
        work_id, recording_id = lookup
        hits = [{'id': work_id}]
    elif isbn:
        found = get(AUDIO, '/api/v1/lookup', isbn=isbn)
        if not found:
            return []
        hits, recording_id = [found['work']], found['recording_id']
    else:
        result = get(AUDIO, '/api/v1/works/search', q=query, limit=min(limit, 3))
        hits = result['results']
        if author:
            hits.sort(key=lambda hit: not any(author.casefold() in p['name'].casefold() for p in hit.get('authors') or []))
    matches = []
    for hit in hits[:3]:
        if not SLUG.fullmatch(hit['id']):
            continue
        work = get(AUDIO, '/api/v1/works/' + quote(hit['id'], safe=''))
        if work and work['id'] == hit['id']:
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


def crossref(query, author, isbn, limit, lookup):
    doi = lookup or re.sub(r'^(?:https?://(?:dx\.)?doi\.org/|doi:\s*)', '', query, flags=re.I)
    if DOI.fullmatch(doi):
        data = get('api.crossref.org', '/works/' + quote(doi, safe=''))
        items = [data['message']] if data and data['message']['DOI'].lower() == doi.lower() else []
    else:
        filters = ['type:' + kind for kind in BOOK_TYPES]
        params = {}
        if isbn:
            filters.append('isbn:' + isbn)
        else:
            params['query.title'] = query
            if author:
                params['query.author'] = author
        data = get('api.crossref.org', '/works', filter=','.join(filters), rows=limit, **params)
        items = data['message']['items']
    return [record for item in items if (record := publication(item, isbn))]


def subjects(records):
    # One batch, keyed strictly by DOI, not by title or result position.
    by_doi = {r['providerId'].split('|')[0]: r for r in records}
    result = get('api.openalex.org', '/works', filter='doi:' + '|'.join(by_doi), select='doi,primary_topic')
    if not result or 'results' not in result:
        raise SourceError()
    for work in result['results']:
        record = by_doi.get((work.get('doi') or '').lower().removeprefix('https://doi.org/'))
        topic = work.get('primary_topic')
        if record and topic:
            levels = [topic.get('field'), topic.get('subfield'), topic]
            record['genres'] = list(dict.fromkeys(v['display_name'] for v in levels if v and v.get('display_name')))


STAX_FIELDS = ('book_state,authors,digital_isbn_13,print_isbn_13,print_softcover_isbn_13,'
               'assignable_isbn_13,book_subjects,publish_date')
_catalogue = []
_expires = 0
_lock = Lock()


def catalogue():
    global _catalogue, _expires
    with _lock:
        if monotonic() < _expires:
            return _catalogue
        books = []
        try:
            for offset in range(0, 2000, 100):
                page = get('openstax.org', '/apps/cms/api/v2/pages/', type='books.Book', fields=STAX_FIELDS,
                           limit=100, offset=offset, order='id')
                if not page or not page.get('items'):
                    raise SourceError()
                books.extend(b for b in page['items'] if b.get('book_state') == 'live')
                if offset + len(page['items']) >= page['meta']['total_count']:
                    break
            else:
                raise SourceError()
            if not books:
                raise SourceError()
        except SourceError:
            if not _catalogue:
                raise
            _expires = monotonic() + 600
            return _catalogue
        _catalogue, _expires = books, monotonic() + 86400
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


def openstax(query, author, isbn, limit, lookup):
    terms = set(re.findall(r'\w+', (query + ' ' + author).casefold()))
    matches = []
    for book in catalogue():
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
