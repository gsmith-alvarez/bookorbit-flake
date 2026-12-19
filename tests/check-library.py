"""Check library and URL selection before any login or registration."""

from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path

from library import BookOrbit, parse_args


legacy = parse_args(["libraries", "--root", "/srv/library", "--port", "8080"])
assert legacy.books == Path("/srv/library/books")
assert legacy.audiobooks == Path("/srv/library/audiobooks")
assert BookOrbit(legacy.url).base == "http://127.0.0.1:8080/api/v1/"

# Wrapper-supplied port must not override a user-provided reverse proxy URL.
audio = parse_args(["--port", "8080", "--audiobooks", "/music/Spoken Word", "libraries",
                    "--url", "https://example.org/reader/"])
assert audio.books is None
assert BookOrbit(audio.url).base == "https://example.org/reader/api/v1/"

books = parse_args(["scopes", "--books", "/data/ebooks", "--subjects", "subjects.json"])
assert books.audiobooks is None

for argv in [
    ["libraries", "--books", "relative"],
    ["scopes", "--audiobooks", "/audio", "--subjects", "subjects.json"],
    ["collections", "--audiobooks", "/audio", "--subjects", "subjects.json"],
]:
    with redirect_stderr(StringIO()):
        try:
            parse_args(argv)
        except SystemExit as exc:
            assert exc.code == 2
        else:
            raise AssertionError(f"expected usage error for {argv}")
