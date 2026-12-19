"""Loopback-only BookOrbit external providers, selectable independently."""

import argparse
import json
import re

from flask import Flask, abort, request
from waitress import serve

from providers import DOI, SLUG, SourceError, audio, crossref, isbn13, openstax, subjects

SOURCES = {'audiosilo-recordings': audio, 'crossref-books': crossref, 'openstax': openstax}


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
        matches = SOURCES[key](query, author, isbn, limit, lookup)
        if identifier:
            matches = [record for record in matches if record['providerId'] == identifier]
            if not matches:
                abort(404)
        partial = False
        if matches and key == 'crossref-books' and openalex:
            try:
                subjects(matches)
            except SourceError:
                # Optional subject classification must not hide a publisher's record.
                partial = True
        return matches[0] if identifier else {'matches': matches, 'partial': partial}

    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--openalex', action='store_true')
    parser.add_argument('--manifest', action='store_true')
    parser.add_argument('sources', nargs='+', choices=SOURCES)
    args = parser.parse_args()
    if args.manifest:
        print(json.dumps([dict(url=f'http://127.0.0.1:{args.port}/{key}', info=info(key, args.openalex))
                          for key in args.sources]))
    else:
        serve(create_app(args.sources, args.openalex), host='127.0.0.1', port=args.port)
