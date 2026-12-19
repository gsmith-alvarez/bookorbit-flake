"""Only the two configured loopback services may receive credentials."""

import json
from http.client import HTTPConnection, HTTPException


class Problem(Exception):
    def __init__(self, message, status=400, *, upstream_status=None):
        super().__init__(message)
        self.status = status
        self.upstream_status = upstream_status


class Api:
    def __init__(self, port, key, prefix):
        self.port = port
        self.key = key
        self.prefix = prefix

    def get(self, path):
        return self.send('GET', path)

    def post(self, path, data=None):
        return self.send('POST', path, data)

    def send(self, method, path, data=None, headers=None):
        service = 'BookOrbit' if self.prefix == '/api/v1' else 'slskd'
        headers = {'X-API-Key': self.key, **(headers or {})}
        if isinstance(data, dict):
            headers['Content-Type'] = 'application/json'
            data = json.dumps(data).encode()
        conn = HTTPConnection('127.0.0.1', self.port, timeout=30)
        try:
            conn.request(method, self.prefix + path, data, headers)
            response = conn.getresponse()
            if not 200 <= response.status < 300:
                code = response.status
                status = code if service == 'BookOrbit' and 400 <= code < 500 else 502
                raise Problem(f'{service} refused {method} {path.split("?")[0]} (HTTP {code}).',
                              status, upstream_status=code)
            body = response.read(16 * 1024 * 1024 + 1)
            if len(body) > 16 * 1024 * 1024:
                raise Problem(f'{service} response too large. Narrow your search.', 502)
            return json.loads(body) if body else None
        except (OSError, HTTPException, json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise Problem(f'Cannot read a response from {service}.', 502) from exc
        finally:
            conn.close()
