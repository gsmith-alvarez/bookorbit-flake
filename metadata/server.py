"""Loopback-only BookOrbit external providers, selectable independently."""

import argparse
import json
import os
from pathlib import Path
import re
import sys
from time import monotonic, time

from flask import Flask, abort, request
from waitress import serve

from providers import DOI, SLUG, SourceError, audio, crossref, isbn13, openstax, refresh_openstax, subjects

SOURCES = {'audiosilo-recordings': audio, 'crossref-books': crossref, 'openstax': openstax}
REQUEST_BUDGET = 15.0


def info(key, openalex):
    common = ['title', 'authors', 'publisher', 'isbn', 'publishedYear', 'language']
    if key == 'audiosilo-recordings':
        name = 'AudioSilo Recordings'
        fields = ['subtitle', 'narrators', 'duration', 'audioCover', 'seriesName', 'seriesIndex']
    elif key == 'crossref-books':
        name = 'Crossref Books + OpenAlex' if openalex else 'Crossref Books'
        fields = ['subtitle', 'genres'] if openalex else ['subtitle']
    else:
        name, fields = 'OpenStax', ['genres']
    return dict(key=key, name=name, version='1.0.0', specVersion='1', lookup=True, idMaxLength=512,
                mediaTypes=['audiobook' if key == 'audiosilo-recordings' else 'book'],
                supportedFields=common + fields, searchParams=['query', 'author', 'mediaType', 'isbn', 'limit'],
                rateLimit=dict(maxConcurrency=1, minIntervalMs=1000 if key == 'crossref-books' else 250),
                authenticationRequired=False, avatarUrl=None, color=None, bookUrlTemplate=None, coverShape=None)


def create_app(enabled, openalex):
    app = Flask(__name__, static_folder=None)

    @app.errorhandler(SourceError)
    def unavailable(error):
        headers = {'Retry-After': str(error.retry_after)} if error.retry_after else {}
        return {'error': 'Metadata source unavailable'}, error.status, headers

    @app.get('/<key>/provider/info')
    def describe(key):
        if key not in enabled:
            abort(404)
        return info(key, openalex)

    @app.get('/<key>/search')
    @app.get('/<key>/book/<path:identifier>')
    def records(key, identifier=None):
        if key not in enabled:
            abort(404)
        query = request.args.get('query', '').strip()
        author = request.args.get('author', '').strip()
        raw = request.args.get('isbn', '').strip()
        limit = max(1, min(10, request.args.get('limit', 5, type=int)))
        lookup = None
        if identifier:
            if len(identifier) > 512:
                abort(404)
            head, sep, raw = identifier.rpartition('|' if key == 'crossref-books' else ':')
            if not sep:
                abort(404)
            if key == 'audiosilo-recordings':
                work, _, recording = head.partition(':')
                if not SLUG.fullmatch(work) or not SLUG.fullmatch(recording):
                    abort(404)
                lookup = (work, recording)
            elif key == 'crossref-books':
                if not DOI.fullmatch(head):
                    abort(404)
                lookup = head
            else:
                if not re.fullmatch(r'[0-9]+', head):
                    abort(404)
                lookup = head
            query, author = '', ''
        elif not (query or raw) or len(query) > 1000 or len(author) > 500:
            abort(400)
        isbn = isbn13(raw)
        if raw and not isbn:
            if identifier:
                abort(404)
            return {'matches': []}
        deadline = monotonic() + REQUEST_BUDGET
        matches = SOURCES[key](query, author, isbn, limit, lookup, deadline=deadline)
        if identifier:
            matches = [record for record in matches if record['providerId'] == identifier]
            if not matches:
                abort(404)
        partial = False
        if matches and key == 'crossref-books' and openalex:
            try:
                subjects(matches, deadline=deadline)
            except SourceError:
                # Optional subject classification must not hide a publisher's record.
                partial = True
        return matches[0] if identifier else {'matches': matches, 'partial': partial}

    return app


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int)
    parser.add_argument('--openalex', action='store_true')
    parser.add_argument('--manifest', action='store_true')
    parser.add_argument('--refresh-openstax', nargs='?', const='', default=None, metavar='PATH')
    parser.add_argument('--max-age', type=float, default=86400)
    parser.add_argument('--force', action='store_true')
    parser.add_argument('sources', nargs='*', choices=SOURCES)
    args = parser.parse_args(argv)
    if args.refresh_openstax is not None:
        if args.manifest or args.port is not None or args.sources:
            parser.error('--refresh-openstax cannot be combined with server flags or sources')
        if args.max_age < 0:
            parser.error('--max-age must be non-negative')
        target_path = args.refresh_openstax or os.environ.get('OPENSTAX_CATALOGUE', '')
        if not target_path:
            parser.error('--refresh-openstax requires a path or OPENSTAX_CATALOGUE')
        target = Path(target_path)
        if not args.force:
            try:
                stat = target.stat()
            except FileNotFoundError:
                stat = None
            if stat is not None:
                age = time() - stat.st_mtime
                if age < args.max_age:
                    print(f'OpenStax catalogue is fresh ({int(age)}s < {int(args.max_age)}s); skipping refresh')
                    return 0
        try:
            books = refresh_openstax(target)
        except (SourceError, OSError) as error:
            print(f'OpenStax catalogue refresh failed: {error}', file=sys.stderr)
            return 1
        print(f'Indexed {len(books)} OpenStax books')
        return 0
    if args.port is None:
        parser.error('the following arguments are required: --port')
    if not args.sources:
        parser.error('the following arguments are required: sources')
    if args.manifest:
        print(json.dumps([dict(url=f'http://127.0.0.1:{args.port}/{key}', info=info(key, args.openalex))
                          for key in args.sources]))
    else:
        serve(create_app(args.sources, args.openalex), host='127.0.0.1', port=args.port)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
