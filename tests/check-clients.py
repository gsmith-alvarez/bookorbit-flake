"""Exercise the scoped write key against a disposable instance, without contacting a downloader."""

import json
import os
import secrets
import subprocess
import sys
from pathlib import Path
from urllib.request import Request, urlopen


def api(path, data=None, **headers):
    request = Request(os.environ['APP_URL'] + '/api/v1/' + path,
                      json.dumps(data).encode() if data is not None else None,
                      {'Content-Type': 'application/json', **headers})
    with urlopen(request, timeout=15) as response:
        return json.load(response)


account = dict(username='trial', password='Qa9!' + secrets.token_hex(18))
api('auth/setup', dict(account, name='Test', email='trial@example.org'),
    **{'x-setup-token': os.environ['SETUP_BOOTSTRAP_TOKEN']})
token = api('auth/login', dict(account, clientKind='native', deviceLabel='test'))['accessToken']
key = api('api-keys', dict(name='connections', access='write', permissions=['manage_app_settings']),
          Authorization='Bearer ' + token)['token']
credentials = Path(os.environ['CREDENTIALS_DIRECTORY'])
(credentials / 'api-key').write_text(key)
requests_key = api('api-keys', dict(name='requests', access='write', permissions=['manage_book_requests']),
                   Authorization='Bearer ' + token)['token']
(credentials / 'requests-key').write_text(requests_key)
(credentials / 'client-1').write_text(secrets.token_hex(16))
config = credentials / 'clients.json'
command = [sys.executable, sys.argv[1], os.environ['PORT'], config]
clients = [dict(name='Torrent', adapterType='qbittorrent', baseUrl='http://127.0.0.1:8181',
                allowPrivateAddress=True, pathMappings=[dict(remotePath='/downloads', localPath='/mnt/torrents')]),
           dict(name='News', adapterType='sabnzbd', baseUrl='http://127.0.0.1:8182', credential='client-1',
                allowPrivateAddress=True, pathMappings=[dict(remotePath='/data', localPath='/mnt/news')])]


def apply():
    config.write_text(json.dumps(clients))
    subprocess.run(command, check=True)
    result = api('admin/download-clients', **{'X-Api-Key': key})['clients']
    return {row['name']: row for row in result}


first = apply()
assert set(first) == {'Torrent', 'News'} and first['News']['hasPassword']
assert first['News']['pathMappings'][0]['localPath'] == '/mnt/news'
clients.pop(0)
clients[0]['priority'] = 8
second = apply()
assert second['News']['priority'] == 8
assert second['News']['pathMappings'] == first['News']['pathMappings']
assert second['Torrent'] == first['Torrent']
clients[0].pop('credential')
clients[0]['baseUrl'] = 'http://127.0.0.1:8183'
config.write_text(json.dumps(clients))
rejected = subprocess.run(command, capture_output=True, text=True)
assert rejected.returncode != 0 and 'passwordFile' in rejected.stderr
