"""Join Gutenberg's offline catalogue to EPUBs published by its generated-files mirror."""

import bz2
import csv
import gzip
import os
import re
import sqlite3
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
from time import time
from urllib.request import urlopen

CATALOGUE = "https://www.gutenberg.org/cache/epub/feeds/pg_catalog.csv.gz"
INVENTORY = "https://gutenberg.pglaf.org/generated-filelist.csv.bz2"
EDITION = re.compile(r"([1-9]\d*)/pg\1(-images-3|-images)?\.epub")
PRIORITY = {"-images-3": 3, "-images": 2, None: 1}


def editions(stream):
    files = {}
    for path, _, size in csv.reader(stream, strict=True):
        match = EDITION.fullmatch(path)
        if match and int(size) > 0:
            book, suffix = match.groups()
            candidate = (PRIORITY[suffix], path, int(size))
            if book not in files or candidate > files[book]:
                files[book] = candidate
    return files


def author_name(authors):
    # The first credit is the primary author, e.g. "Austen, Jane, 1775-1817".
    credit = authors.partition(";")[0].partition(" [")[0].strip()
    name = re.split(r", (?:ca\. |approximately |active |died |born )?[-?\d]", credit, 1)[0]
    return " ".join(reversed(name.split(", ", 1)))


def books(stream, files):
    for row in csv.DictReader(stream, strict=True):
        book = row["Text#"]
        if row["Type"] != "Text" or book not in files:
            continue
        _, path, size = files[book]
        title = " ".join(row["Title"].split())
        yield int(book), title, author_name(row["Authors"]), row["Language"], path, size


def refresh(target):
    with urlopen(INVENTORY, timeout=60) as response, bz2.open(response, "rt", newline="", encoding="utf-8") as stream:
        files = editions(stream)

    # Never expose a partially downloaded or rebuilt database to a running server.
    with TemporaryDirectory(dir=target.parent) as temp:
        stage = Path(temp) / target.name
        with closing(sqlite3.connect(stage)) as db, db:
            db.execute("""CREATE VIRTUAL TABLE books USING fts5(
                title, author, languages UNINDEXED, path UNINDEXED, size UNINDEXED,
                tokenize='unicode61 remove_diacritics 2')""")
            with urlopen(CATALOGUE, timeout=60) as response, gzip.open(response, "rt", newline="", encoding="utf-8-sig") as stream:
                db.executemany("INSERT INTO books(rowid,title,author,languages,path,size) VALUES(?,?,?,?,?,?)", books(stream, files))
            count = db.execute("SELECT count(*) FROM books").fetchone()[0]
            if count < 70000:
                raise ValueError(f"Incomplete Gutenberg catalogue: only {count} EPUBs")
            db.execute("INSERT INTO books(books) VALUES('optimize')")
        stage.replace(target)
        print(f"Indexed {count} Project Gutenberg EPUBs")


if __name__ == "__main__":
    target = Path(os.environ["CACHE_DIRECTORY"]) / "catalogue.sqlite"
    # A daily timer retries failed refreshes without downloading fresh data on each boot.
    if not target.exists() or time() - target.stat().st_mtime >= 7 * 86400:
        refresh(target)
