"""Only run in the disposable BookOrbit integration cluster."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from uuid import uuid4
from zipfile import ZipFile

from api import Api, Problem
from app import create_app
from bookorbit import plan, upload


def sql(statement):
    return subprocess.check_output(['psql', '-XqtA', '-v', 'ON_ERROR_STOP=1', '-U', 'bookorbit', '-d', 'bookorbit', '-c', statement], text=True).strip()


credentials = Path(os.environ['CREDENTIALS_DIRECTORY'])
key = (credentials / 'requests-key').read_text()
port = int(os.environ['PORT'])
api = Api(port, key, '/api/v1')
owner = int(api.get('/auth/me')['id'])
with TemporaryDirectory() as tmp:
    root = Path(tmp)
    web = create_app(port, Api(1, '', '/api/v0'), root, root).test_client()
    headers = {'Authorization': 'Bearer ' + key}
    assert web.get('/api/requests').status_code == 401
    assert web.get('/api/jobs', headers={'Authorization': 'Bearer ' + (credentials / 'api-key').read_text()}).status_code == 403
    assert web.post('/api/queue', headers=headers, json={'id': 'made-up', 'path': '/music'}).status_code == 409
    for kind, library, names in [('ebook', 10, ['Orchard.epub']), ('audiobook', 20, ['01.mp3', '02.mp3'])]:
        identifier = int(sql(f"""INSERT INTO book_requests (user_id, media_kind, status, title, target_library_id, target_folder_id, dedupe_key)
            VALUES ({owner}, '{kind}', 'approved', 'Orchard', {library}, {library + 1}, '{uuid4()}') RETURNING id"""))
        response = web.get('/api/requests', headers=headers)
        assert response.status_code == 200, response.json
        assert identifier in [r['id'] for r in response.json['requests']]
        files = []
        for name in names:
            file = root / name
            if kind == 'ebook':
                with ZipFile(file, 'w') as epub:
                    epub.writestr('mimetype', 'application/epub+zip')
                    epub.writestr('META-INF/container.xml', '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
                    epub.writestr('book.opf', '<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Orchard</dc:title><dc:language>en</dc:language><dc:identifier id="id">demo</dc:identifier></metadata><manifest><item id="page" href="page.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="page"/></spine></package>')
                    epub.writestr('page.xhtml', '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Orchard</title></head><body><p>Orchard</p></body></html>')
            else:
                subprocess.run(['ffmpeg', '-loglevel', 'error', '-f', 'lavfi', '-i', 'anullsrc', '-t', '1', str(file)], check=True)
            files.append(dict(name=name, size=file.stat().st_size))
        plan(api, identifier, files)
        assert sql(f'SELECT count(*) FROM book_request_downloads WHERE request_id={identifier}') == '0'
        attempts = []
        progress = []
        def source(entry):
            return (root / entry['name']).open('rb')
        def pause(amount):
            raise InterruptedError
        if kind == 'audiobook':
            try:
                upload(api, identifier, files, source, None, attempts.append, pause)
            except InterruptedError:
                pass
            assert len(attempts) == 1
            try:
                upload(api, identifier, files, source, attempts[0] + 1, attempts.append, progress.append)
            except Problem as exc:
                assert 'no longer active' in str(exc)
            else:
                raise AssertionError('accepted a different upload attempt')
        upload(api, identifier, files, source, attempts[0] if attempts else None, attempts.append, progress.append)
        assert len(attempts) == 1 and progress[-1] == sum(f['size'] for f in files)
        rows = sql(f"SELECT path FROM book_request_upload_files WHERE download_id={attempts[0]} AND status='received' ORDER BY path")
        assert rows.splitlines() == names, rows
        print('BookOrbit received', kind, names)
