from contextlib import redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Barrier, Event, Lock, Thread
from time import time
from unittest.mock import patch

import providers
from providers import (
    SourceError,
    TTLCache,
    audio,
    catalogue,
    crossref,
    get,
    isbn13,
    openstax,
    publication,
    recordings,
    refresh_openstax,
    subjects,
    textbook,
)
import server
from server import create_app


def reset_state():
    providers._audio_cache.clear()
    providers._crossref_cache.clear()
    providers._openalex_cache.clear()
    with providers._lock:
        providers._catalogue = []
        providers._expires = 0.0
        providers._catalogue_path = None
        providers._catalogue_sig = None


assert isbn13('0-306-40615-2') == '9780306406157'
assert isbn13('0-8044-2957-X') == '9780804429573'
assert isbn13('9780306406158') is None
assert isbn13('0-306-40615-3') is None

book = {'DOI': '10.1007/978-0-387-84858-7', 'type': 'book', 'title': ['The Elements of Statistical Learning'],
        'ISBN': ['9780387848570', '9780387848587'], 'isbn-type': [{'type': 'electronic', 'value': '9780387848587'}]}
print_copy = publication(book, '9780387848570')
digital = publication(book, None)
assert print_copy['isbn13'] == '9780387848570' and digital['isbn13'] == '9780387848587'
assert print_copy['providerId'] != digital['providerId']
assert publication(book, '9780387216065') is None
assert publication(dict(book, type='book-chapter'), None) is None

volume = dict(id=74, title='Calculus Volume 1', digital_isbn_13='978-1-947172-13-5',
              print_isbn_13='978-1-938168-02-4', meta=dict(locale='en', html_url='https://openstax.org/details/books/calculus-volume-1'))
assert textbook(volume, '9781947172142') is None
assert textbook(volume, '9781938168024')['isbn13'] == '9781938168024'
assert textbook(volume, None)['isbn13'] == '9781947172135'

work = dict(title='The Hobbit', id='the-hobbit', series=[dict(name='The Lord of the Rings', position='0.5')],
            recordings=[dict(id='full-cast', runtime_min=253, narrators=[dict(name='Full Cast')]),
                        dict(id='andy-serkis-2020', runtime_min=624, narrators=[dict(name='Andy Serkis')])])
first, second = recordings(work)
assert first['providerId'] != second['providerId']
assert second['narrators'] == ['Andy Serkis'] and second['duration'] == 37440
assert second['series'][0]['sequence'] == '0.5'
work['recordings'].reverse()
assert list(recordings(work, 'andy-serkis-2020')) == [second]
assert not list(recordings(work, 'removed-recording'))
assert not list(recordings(work, isbn='9780306406157'))

client = create_app(['crossref-books'], False).test_client()
assert client.get('/openstax/provider/info').status_code == 404
assert client.get('/crossref-books/search?query=Calculus&isbn=9780306406158').json == {'matches': []}
assert client.get('/crossref-books/book/not-a-doi%7C').status_code == 404
assert 'genres' not in client.get('/crossref-books/provider/info').json['supportedFields']


# 1. TTLCache: bounded size, LRU eviction, TTL expiry, and cached falsy/None values.
now = [100.0]
with patch('providers.monotonic', side_effect=lambda: now[0]):
    cache = TTLCache(maxsize=2, ttl=10.0)
    cache.set('a', None)
    cache.set('b', 2)
    assert cache.get('a', providers._MISSING) is None  # touches 'a' as MRU
    cache.set('c', 3)  # evicts 'b' (LRU), keeps 'a' and 'c'
    assert cache.get('b', providers._MISSING) is providers._MISSING
    assert cache.get('a', providers._MISSING) is None
    assert cache.get('c') == 3
    assert len(cache) == 2
    now[0] = 110.0
    assert cache.get('a', providers._MISSING) is providers._MISSING
    assert cache.get('c', providers._MISSING) is providers._MISSING
    assert len(cache) == 0


# 2. Singleflight + AudioSilo work caching (concurrent identical lookups + no error caching).
reset_state()
calls = []
calls_lock = Lock()
entered = Event()
release = Event()


def fake_audio_get(host, path, *, timeout=5.0, deadline=None, **params):
    assert host == 'meta.audiosilo.app'
    with calls_lock:
        calls.append(path)
    entered.set()
    release.wait(timeout=5)
    return dict(id='shared-work', title='Shared Work', recordings=[dict(id='rec-1', runtime_min=60)])


results = []
errors = []


def worker():
    try:
        results.append(audio('', '', None, 5, ('shared-work', 'rec-1')))
    except Exception as exc:
        errors.append(exc)


with patch('providers.get', side_effect=fake_audio_get):
    threads = [Thread(target=worker) for _ in range(5)]
    for t in threads:
        t.start()
    assert entered.wait(timeout=5)
    # Give sibling threads a moment to join the in-flight call before releasing.
    Event().wait(0.05)
    release.set()
    for t in threads:
        t.join(timeout=5)

assert not errors
assert len(calls) == 1
assert len(results) == 5
assert all(r[0]['providerId'] == 'shared-work:rec-1:' for r in results)
# Subsequent lookup is served from TTL cache without calling upstream.
with patch('providers.get', side_effect=AssertionError('unexpected upstream call')):
    cached = audio('', '', None, 5, ('shared-work', 'rec-1'))
    assert cached[0]['providerId'] == 'shared-work:rec-1:'

# Transient errors are coalesced across concurrent callers and never cached.
reset_state()
fail_calls = []
fail_entered = Event()
fail_release = Event()


def flaky_get(host, path, *, timeout=5.0, deadline=None, **params):
    with calls_lock:
        fail_calls.append(path)
        attempt = len(fail_calls)
    if attempt == 1:
        fail_entered.set()
        fail_release.wait(timeout=5)
        raise SourceError(503)
    return dict(id='flaky-work', title='Recovered', recordings=[dict(id='rec-2', runtime_min=30)])


fail_errors = []


def fail_worker():
    try:
        audio('', '', None, 5, ('flaky-work', 'rec-2'))
    except SourceError as exc:
        fail_errors.append(exc.status)


with patch('providers.get', side_effect=flaky_get):
    threads = [Thread(target=fail_worker) for _ in range(3)]
    for t in threads:
        t.start()
    assert fail_entered.wait(timeout=5)
    Event().wait(0.05)
    fail_release.set()
    for t in threads:
        t.join(timeout=5)
    assert fail_errors == [503, 503, 503]
    assert len(fail_calls) == 1
    recovered = audio('', '', None, 5, ('flaky-work', 'rec-2'))
    assert recovered[0]['title'] == 'Recovered'
    assert len(fail_calls) == 2


# 3. AudioSilo parallel fetch preserves deterministic hits order and shares request deadline.
reset_state()
barrier = Barrier(3, timeout=5)
observed_deadlines = []


def parallel_audio_get(host, path, *, timeout=5.0, deadline=None, **params):
    observed_deadlines.append((path, deadline))
    if path == '/api/v1/works/search':
        return {'results': [{'id': 'work-a'}, {'id': 'work-b'}, {'id': 'work-c'}]}
    work_id = path.rsplit('/', 1)[-1]
    barrier.wait()  # Would raise BrokenBarrierError if fetched sequentially.
    return dict(id=work_id, title=work_id.upper(), recordings=[dict(id=f'rec-{work_id}', runtime_min=10)])


req_deadline = providers.monotonic() + 15.0
with patch('providers.get', side_effect=parallel_audio_get):
    ordered = audio('query', None, None, 5, None, deadline=req_deadline)
assert [r['providerId'] for r in ordered] == [
    'work-a:rec-work-a:',
    'work-b:rec-work-b:',
    'work-c:rec-work-c:',
]
assert len(observed_deadlines) == 4
assert all(dl == req_deadline for _, dl in observed_deadlines)

# AudioSilo partial failure preserves parallel fetch, order, and shared deadline.
reset_state()
partial_barrier = Barrier(3, timeout=5)
partial_deadlines = []


def partial_audio_get(host, path, *, timeout=5.0, deadline=None, **params):
    partial_deadlines.append((path, deadline))
    if path == '/api/v1/works/search':
        return {'results': [{'id': 'work-a'}, {'id': 'work-b'}, {'id': 'work-c'}]}
    work_id = path.rsplit('/', 1)[-1]
    partial_barrier.wait()
    if work_id == 'work-b':
        raise SourceError(503)
    return dict(id=work_id, title=work_id.upper(), recordings=[dict(id=f'rec-{work_id}', runtime_min=10)])


partial_deadline = providers.monotonic() + 15.0
with patch('providers.get', side_effect=partial_audio_get):
    partial_results = audio('query', None, None, 5, None, deadline=partial_deadline)
assert [r['providerId'] for r in partial_results] == [
    'work-a:rec-work-a:',
    'work-c:rec-work-c:',
]
assert len(partial_deadlines) == 4
assert all(dl == partial_deadline for _, dl in partial_deadlines)

# Leading successful work supplies enough recordings despite a subsequent failed work.
reset_state()


def leading_ok_trailing_fail_get(host, path, *, timeout=5.0, deadline=None, **params):
    if path == '/api/v1/works/search':
        return {'results': [{'id': 'work-a'}, {'id': 'work-b'}]}
    if path.endswith('/work-b'):
        raise SourceError(503)
    return dict(id='work-a', title='Work A', recordings=[
        dict(id='rec-1', runtime_min=10),
        dict(id='rec-2', runtime_min=20),
    ])


with patch('providers.get', side_effect=leading_ok_trailing_fail_get):
    leading_results = audio('query', None, None, 2, None, deadline=providers.monotonic() + 15.0)
assert [r['providerId'] for r in leading_results] == ['work-a:rec-1:', 'work-a:rec-2:']

# All requested works failing propagates a real upstream SourceError, not empty success.
reset_state()


def all_fail_audio_get(host, path, *, timeout=5.0, deadline=None, **params):
    if path == '/api/v1/works/search':
        return {'results': [{'id': 'work-a'}, {'id': 'work-b'}]}
    if path.endswith('/work-a'):
        raise SourceError(429, retry_after=12)
    raise SourceError(503)


with patch('providers.get', side_effect=all_fail_audio_get):
    try:
        audio('query', None, None, 5, None, deadline=providers.monotonic() + 15.0)
    except SourceError as exc:
        assert exc.status == 429
        assert exc.retry_after == 12
    else:
        raise AssertionError('expected SourceError')

# Non-SourceError exceptions are not suppressed.
reset_state()


def unexpected_audio_error_get(host, path, *, timeout=5.0, deadline=None, **params):
    if path == '/api/v1/works/search':
        return {'results': [{'id': 'work-a'}, {'id': 'work-b'}]}
    if path.endswith('/work-a'):
        raise RuntimeError('boom')
    return dict(id='work-b', title='Work B', recordings=[dict(id='rec-b', runtime_min=10)])


with patch('providers.get', side_effect=unexpected_audio_error_get):
    try:
        audio('query', None, None, 5, None, deadline=providers.monotonic() + 15.0)
    except RuntimeError as exc:
        assert str(exc) == 'boom'
    else:
        raise AssertionError('expected RuntimeError')

# Deadline enforcement in get(): <= 0.05s aborts with 504 before opening a connection.
with patch('providers.HTTPSConnection') as conn_cls:
    try:
        get('example.org', '/slow', deadline=providers.monotonic() + 0.04)
    except SourceError as exc:
        assert exc.status == 504
    else:
        raise AssertionError('expected SourceError(504)')
    conn_cls.assert_not_called()

# Deadline enforcement in get(): timeout clamped to remaining budget; TimeoutError -> 504.
seen_timeouts = []


class FakeConn:
    def __init__(self, host, timeout=None):
        seen_timeouts.append((host, timeout))

    def request(self, *args, **kwargs):
        raise TimeoutError('timed out')

    def close(self):
        pass


clock_now = [50.0]
with patch('providers.monotonic', side_effect=lambda: clock_now[0]), \
        patch('providers.HTTPSConnection', side_effect=FakeConn):
    try:
        get('example.org', '/slow', timeout=5.0, deadline=51.2)
    except SourceError as exc:
        assert exc.status == 504
    else:
        raise AssertionError('expected SourceError(504)')
assert len(seen_timeouts) == 1
assert seen_timeouts[0][0] == 'example.org'
assert abs(seen_timeouts[0][1] - 1.2) < 1e-6

# Server passes a ~15s shared deadline into provider calls.
reset_state()
server_deadlines = []


def capture_audio(query, author, isbn, limit, lookup, deadline=None):
    server_deadlines.append(deadline - providers.monotonic())
    raise SourceError(504)


with patch.dict(server.SOURCES, {'audiosilo-recordings': capture_audio}):
    audio_client = create_app(['audiosilo-recordings'], False).test_client()
    resp = audio_client.get('/audiosilo-recordings/search?query=Hobbit')
    assert resp.status_code == 504
assert len(server_deadlines) == 1
assert 10.0 < server_deadlines[0] <= 15.0


# 4. OpenStax persistent atomic refresh, mtime hot-reload, outage serving, and CLI.
def make_stax_book(book_id, title, state='live'):
    return dict(
        id=book_id,
        title=title,
        book_state=state,
        authors=[dict(type='author', value=dict(name='OpenStax Author'))],
        digital_isbn_13='978-1-947172-13-5',
        book_subjects=[dict(subject_name='Math')],
        publish_date='2020-01-01',
        meta=dict(locale='en', html_url=f'https://openstax.org/details/books/{book_id}'),
    )


def paged_stax_get(host, path, *, timeout=5.0, deadline=None, **params):
    assert host == 'openstax.org'
    offset = params['offset']
    if offset == 0:
        return dict(items=[make_stax_book(1, 'Algebra One'), make_stax_book(2, 'Draft Book', state='draft')],
                    meta=dict(total_count=101))
    assert offset == 100
    return dict(items=[make_stax_book(3, 'Calculus One')], meta=dict(total_count=101))


with TemporaryDirectory() as tmp:
    cat_path = Path(tmp) / 'openstax.json'
    with patch('providers.get', side_effect=paged_stax_get):
        books = refresh_openstax(cat_path)
    assert [b['id'] for b in books] == [1, 3]
    assert cat_path.exists()
    assert list(Path(tmp).iterdir()) == [cat_path]  # No stray temp files.
    assert (cat_path.stat().st_mode & 0o777) == 0o644

    # Upstream failure during refresh must preserve the existing good catalogue.
    before_bytes = cat_path.read_bytes()
    with patch('providers.get', side_effect=SourceError(503)):
        try:
            refresh_openstax(cat_path)
        except SourceError:
            pass
        else:
            raise AssertionError('expected SourceError')
    assert cat_path.read_bytes() == before_bytes

    # Refresh returning only malformed entries preserves the existing good catalogue.
    with patch('providers.get', return_value={'items': [{'id': 99, 'book_state': 'live'}], 'meta': {'total_count': 1}}):
        try:
            refresh_openstax(cat_path)
        except SourceError:
            pass
        else:
            raise AssertionError('expected SourceError')
    assert cat_path.read_bytes() == before_bytes

    # catalogue() loads persisted file without calling upstream or writing.
    reset_state()
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(cat_path)}), \
            patch('providers.get') as get_mock, \
            patch('providers._write_catalogue_atomic') as write_mock:
        loaded = openstax('Calculus One', '', None, 5, None)
        assert [r['title'] for r in loaded] == ['Calculus One']
        get_mock.assert_not_called()
        write_mock.assert_not_called()

    # Hot-reload when timer atomically replaces the catalogue file (no GET or write).
    replacement = Path(tmp) / 'replacement.json'
    replacement.write_text(json.dumps([make_stax_book(9, 'Linear Algebra Live')]), encoding='utf-8')
    os.replace(replacement, cat_path)
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(cat_path)}), \
            patch('providers.get') as get_mock, \
            patch('providers._write_catalogue_atomic') as write_mock:
        reloaded = catalogue()
        assert [b['title'] for b in reloaded] == ['Linear Algebra Live']
        get_mock.assert_not_called()
        write_mock.assert_not_called()

    # Stale persisted catalogue is served offline without calling upstream or writing.
    reset_state()
    old_time = time() - 100000
    os.utime(cat_path, (old_time, old_time))
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(cat_path)}), \
            patch('providers.get') as get_mock, \
            patch('providers._write_catalogue_atomic') as write_mock:
        stale = catalogue()
        assert [b['title'] for b in stale] == ['Linear Algebra Live']
        get_mock.assert_not_called()
        write_mock.assert_not_called()

    # Atomic replacement with corrupt/unusable file keeps serving last good snapshot offline.
    bad_replacement = Path(tmp) / 'corrupt.json'
    for payload in ('{not json', '[]', '["not-a-dict"]', '[{}]'):
        bad_replacement.write_text(payload, encoding='utf-8')
        os.replace(bad_replacement, cat_path)
        with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(cat_path)}), \
                patch('providers.get') as get_mock, \
                patch('providers._write_catalogue_atomic') as write_mock:
            kept = catalogue()
            assert [b['title'] for b in kept] == ['Linear Algebra Live']
            get_mock.assert_not_called()
            write_mock.assert_not_called()

    # Missing file after a good load keeps serving last good snapshot offline.
    missing_after_good = Path(tmp) / 'disappeared.json'
    missing_after_good.write_text(json.dumps([make_stax_book(11, 'Saved Book')]), encoding='utf-8')
    reset_state()
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(missing_after_good)}), \
            patch('providers.get') as get_mock:
        assert [b['title'] for b in catalogue()] == ['Saved Book']
        missing_after_good.unlink()
        assert [b['title'] for b in catalogue()] == ['Saved Book']
        get_mock.assert_not_called()

    # Malformed entries in an otherwise valid snapshot do not break searches.
    mixed_path = Path(tmp) / 'mixed.json'
    mixed_path.write_text(json.dumps([
        {'id': 1},
        {'id': 2, 'title': 'Broken Meta', 'meta': None},
        {'id': True, 'title': 'Bool Id', 'meta': {'locale': 'en', 'html_url': 'https://openstax.org/x'}},
        dict(make_stax_book(12, 'Physics One'), authors='invalid', book_subjects=[None], digital_isbn_13=12345, publish_date=2021),
    ]), encoding='utf-8')
    reset_state()
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(mixed_path)}), \
            patch('providers.get') as get_mock:
        found = openstax('Physics One', '', None, 5, None)
        assert [r['title'] for r in found] == ['Physics One']
        assert found[0]['authors'] == []
        assert found[0]['genres'] == []
        assert found[0]['publishedYear'] == ''
        get_mock.assert_not_called()

    # Cold start with missing or corrupt/unusable file raises SourceError(503) with no GET.
    stax_client = create_app(['openstax'], False).test_client()
    missing_path = Path(tmp) / 'never-created.json'
    reset_state()
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(missing_path)}), \
            patch('providers.get') as get_mock:
        try:
            catalogue()
        except SourceError as exc:
            assert exc.status == 503
        else:
            raise AssertionError('expected SourceError(503)')
        resp = stax_client.get('/openstax/search?query=Physics')
        assert resp.status_code == 503
        get_mock.assert_not_called()

    unusable_path = Path(tmp) / 'unusable.json'
    for payload in ('{not json', '[]', '["not-a-dict"]', '[{}]'):
        unusable_path.write_text(payload, encoding='utf-8')
        reset_state()
        with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(unusable_path)}), \
                patch('providers.get') as get_mock:
            try:
                catalogue()
            except SourceError as exc:
                assert exc.status == 503
            else:
                raise AssertionError('expected SourceError(503)')
            get_mock.assert_not_called()

    # CLI --refresh-openstax skips when fresh, refreshes when stale or --force, uses env var.
    fresh_out = io.StringIO()
    with patch.dict(os.environ, {'OPENSTAX_CATALOGUE': str(cat_path)}):
        now_ts = time()
        cat_path.write_text(json.dumps([make_stax_book(9, 'Linear Algebra Live')]), encoding='utf-8')
        os.utime(cat_path, (now_ts, now_ts))
        with patch('providers.get', side_effect=AssertionError('should skip fresh file')), \
                redirect_stdout(fresh_out):
            assert server.main(['--refresh-openstax']) == 0
        assert 'skipping refresh' in fresh_out.getvalue()

        forced_out = io.StringIO()
        with patch('providers.get', side_effect=paged_stax_get), redirect_stdout(forced_out):
            assert server.main(['--refresh-openstax', '--force']) == 0
        assert 'Indexed 2 OpenStax books' in forced_out.getvalue()

        os.utime(cat_path, (old_time, old_time))
        err_out = io.StringIO()
        with patch('providers.get', side_effect=SourceError(503)), redirect_stderr(err_out):
            assert server.main(['--refresh-openstax', str(cat_path), '--max-age', '86400']) == 1
        assert 'failed' in err_out.getvalue()

    # Unset OPENSTAX_CATALOGUE falls back cleanly to in-memory cache.
    reset_state()
    env = {k: v for k, v in os.environ.items() if k != 'OPENSTAX_CATALOGUE'}
    with patch.dict(os.environ, env, clear=True), \
            patch('providers.get', side_effect=paged_stax_get) as stax_mock:
        assert len(catalogue()) == 2
        assert len(catalogue()) == 2
        assert stax_mock.call_count == 2  # Two pages once, then served from memory.

# Manifest CLI flag remains intact.
manifest_out = io.StringIO()
with redirect_stdout(manifest_out):
    assert server.main(['--port', '16063', '--openalex', 'audiosilo-recordings', 'openstax', 'crossref-books', '--manifest']) == 0
manifest = json.loads(manifest_out.getvalue())
assert [entry['info']['key'] for entry in manifest] == ['audiosilo-recordings', 'openstax', 'crossref-books']


# 5. Crossref DOI cache hit and OpenAlex partial-cache batch enrichment.
reset_state()
doi_a = '10.1000/book-a'
doi_b = '10.1000/book-b'
doi_c = '10.1000/book-c'
crossref_calls = []


def fake_crossref_get(host, path, *, timeout=5.0, deadline=None, **params):
    assert host == 'api.crossref.org'
    crossref_calls.append(path)
    return {'message': {'DOI': doi_a.upper(), 'type': 'book', 'title': ['Book A'], 'ISBN': ['9780306406157']}}


with patch('providers.get', side_effect=fake_crossref_get):
    first_cr = crossref('', None, None, 5, doi_a.upper())
    second_cr = crossref('', None, None, 5, doi_a)
assert len(crossref_calls) == 1
assert first_cr == second_cr
assert first_cr[0]['providerId'] == f'{doi_a}|9780306406157'

openalex_queries = []


def fake_openalex_get(host, path, *, timeout=5.0, deadline=None, **params):
    assert host == 'api.openalex.org'
    requested = params['filter'].removeprefix('doi:').split('|')
    openalex_queries.append(requested)
    topics = {
        doi_a: {'display_name': 'Algebra', 'field': {'display_name': 'Math'}, 'subfield': {'display_name': 'Pure Math'}},
        doi_b: {'display_name': 'Optics', 'field': {'display_name': 'Physics'}, 'subfield': {'display_name': 'Physics'}},
    }
    return {
        'results': [
            {'doi': f'https://doi.org/{doi}', 'primary_topic': topics[doi]}
            for doi in requested if doi in topics
        ]
    }


batch1 = [{'providerId': f'{doi_a}|111'}, {'providerId': f'{doi_a}|222'}, {'providerId': f'{doi_b}|333'}]
batch2 = [{'providerId': f'{doi_b}|333'}, {'providerId': f'{doi_c}|444'}]
batch3 = [{'providerId': f'{doi_a}|111'}, {'providerId': f'{doi_b}|333'}, {'providerId': f'{doi_c}|444'}]
with patch('providers.get', side_effect=fake_openalex_get):
    subjects(batch1)
    batch1[0]['genres'].append('MUTATED')
    subjects(batch2)
    subjects(batch3)

assert openalex_queries == [[doi_a, doi_b], [doi_c]]
assert batch1[1]['genres'] == ['Math', 'Pure Math', 'Algebra']  # Same DOI edition also enriched, not mutated.
assert batch1[2]['genres'] == ['Physics', 'Optics']
assert batch2[0]['genres'] == ['Physics', 'Optics']
assert 'genres' not in batch2[1]  # No primary_topic, cached as empty without setting key.
assert batch3[0]['genres'] == ['Math', 'Pure Math', 'Algebra']
assert batch3[1]['genres'] == ['Physics', 'Optics']
assert 'genres' not in batch3[2]

# OpenAlex SourceError is not cached and yields partial=True via server.
reset_state()


def cr_ok_oa_fail(host, path, *, timeout=5.0, deadline=None, **params):
    if host == 'api.crossref.org':
        return {'message': {'DOI': doi_a, 'type': 'book', 'title': ['Book A'], 'ISBN': ['9780306406157']}}
    raise SourceError(503)


with patch('providers.get', side_effect=cr_ok_oa_fail):
    oa_client = create_app(['crossref-books'], True).test_client()
    resp = oa_client.get(f'/crossref-books/search?query=doi:{doi_a}')
    assert resp.status_code == 200
    assert resp.json['partial'] is True
    assert len(resp.json['matches']) == 1
assert len(providers._openalex_cache) == 0

# Overlapping concurrent OpenAlex batches fetch each DOI at most once.
reset_state()
overlap_queries = []
overlap_lock = Lock()
overlap_entered = Event()
overlap_release = Event()


def overlap_openalex_get(host, path, *, timeout=5.0, deadline=None, **params):
    requested = params['filter'].removeprefix('doi:').split('|')
    with overlap_lock:
        overlap_queries.append(requested)
        first_call = len(overlap_queries) == 1
    if first_call:
        overlap_entered.set()
        overlap_release.wait(timeout=5)
    return {
        'results': [
            {'doi': f'https://doi.org/{doi}', 'primary_topic': {'display_name': doi.upper()}}
            for doi in requested
        ]
    }


rec_ab = [{'providerId': f'{doi_a}|1'}, {'providerId': f'{doi_b}|2'}]
rec_bc = [{'providerId': f'{doi_b}|2'}, {'providerId': f'{doi_c}|3'}]
with patch('providers.get', side_effect=overlap_openalex_get):
    t1 = Thread(target=subjects, args=(rec_ab,))
    t2 = Thread(target=subjects, args=(rec_bc,))
    t1.start()
    assert overlap_entered.wait(timeout=5)
    t2.start()
    Event().wait(0.05)
    overlap_release.set()
    t1.join(timeout=5)
    t2.join(timeout=5)

flat = [doi for q in overlap_queries for doi in q]
assert sorted(flat) == [doi_a, doi_b, doi_c]
assert len(flat) == len(set(flat)) == 3
assert rec_ab[0]['genres'] == [doi_a.upper()]
assert rec_ab[1]['genres'] == [doi_b.upper()]
assert rec_bc[0]['genres'] == [doi_b.upper()]
assert rec_bc[1]['genres'] == [doi_c.upper()]

print('check-metadata.py: OK')
