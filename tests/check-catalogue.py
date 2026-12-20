"""Exercise the actual approval runner and release picker in the disposable server."""
import os
import subprocess
from pathlib import Path
from time import monotonic, sleep
from uuid import uuid4

from api import Api, Problem


key = (Path(os.environ['CREDENTIALS_DIRECTORY']) / 'requests-key').read_text()
api = Api(int(os.environ['PORT']), key, '/api/v1')
owner = int(api.get('/auth/me')['id'])
queries = Path(os.environ['APP_DATA_PATH']) / 'catalogue-queries'
request_id = int(subprocess.check_output([
    'psql', '-XqtA', '-v', 'ON_ERROR_STOP=1', '-U', 'bookorbit', '-d', 'bookorbit', '-c',
    f"""INSERT INTO book_requests (user_id, media_kind, status, title, target_library_id, target_folder_id, dedupe_key)
        VALUES ({owner}, 'ebook', 'pending', 'Optics', 10, 11, '{uuid4()}') RETURNING id""",
]))
base = f'/admin/book-requests/{request_id}'
api.post(base + '/approve', {})
# Approval returns before automation hands the request back to the moderator.
deadline = monotonic() + 10
while True:
    rows = api.get('/admin/book-requests?status=approved')['items']
    if any(row['id'] == request_id and row['failureCode'] == 'BELOW_SCORE_FLOOR' for row in rows):
        break
    if monotonic() >= deadline:
        raise AssertionError('Automatic search never handed the request back')
    sleep(0.1)
assert not queries.exists(), 'Automatic approval contacted the catalogue'

result = api.get(base + '/releases')
assert queries.read_text().splitlines() == ['Optics']
assert result['releases'] == [] and result['indexers'][0]['count'] == 0, result
assert result['indexers'][0]['catalogueCount'] == 3, result
book, observed, unknown = result['catalogue']
assert book['indexerName'] == 'Local bibliography' and book['source'] == 'Reading list'
assert book['year'] == '2017' and 'seeders' not in book
assert observed['seeders'] == 0 and observed['leechers'] == 2 and observed['checkedAt'] == '2026-01-01T00:00:00.000Z'
assert unknown['seeders'] is None and unknown['checkedAt'] is None
assert 'guid' not in unknown and 'url' not in unknown
try:
    api.post(base + '/releases/inspect', {'indexerId': result['indexers'][0]['indexerId'], 'releaseGuid': 'not-a-release'})
except Problem as error:
    assert error.status == 400, error
else:
    raise AssertionError('Catalogue record became an actionable release')
assert api.post(base + '/releases/search', {'title': 'Unlisted'})['catalogue'] == []
