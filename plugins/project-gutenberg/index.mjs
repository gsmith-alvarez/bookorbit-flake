import { DatabaseSync } from 'node:sqlite';

// Open per request: an atomic refresh replaces the file while BookOrbit is running.
function catalogue(read) {
  const db = new DatabaseSync(process.env.GUTENBERG_INDEX, { readOnly: true });
  try {
    return read(db);
  } finally {
    db.close();
  }
}

function terms(text) {
  // Quote individual words so user input never becomes an FTS operator.
  return (text.match(/[\p{L}\p{N}]+/gu) ?? []).map(word => `"${word}"`);
}

export default {
  apiVersion: 1,
  version: '1.0.0',
  type: 'project-gutenberg',
  label: 'Project Gutenberg (local catalogue)',
  requiresCredential: false,
  credentialKind: null,
  mediaKinds: ['ebook'],
  usesCategories: false,
  seedsBack: false,
  defaultBaseUrl: 'https://gutenberg.pglaf.org/cache/epub',
  baseUrlHint: 'Generated EPUB mirror. Searches use the local catalogue only.',

  async test() {
    const book = catalogue(db => db.prepare('SELECT rowid FROM books LIMIT 1').get());
    return book ? { success: true, indexerName: this.label } : { success: false, error: 'Empty Gutenberg catalogue' };
  },

  async search(query, config, host) {
    if (query.mediaKind !== 'ebook') return [];
    const title = terms(host.buildSearchText({ ...query, author: null }));
    if (!title.length) return [];
    const author = terms(query.author ?? '');
    let match = `title : (${title.join(' ')})`;
    if (author.length) match += ` AND author : (${author.join(' OR ')})`;
    const rows = catalogue(db => db.prepare(`
      SELECT rowid, title, author, languages, size FROM books
      WHERE books MATCH ? AND (? IS NULL OR instr('; ' || languages || ';', '; ' || ? || ';') > 0)
      ORDER BY rank LIMIT ?
    `).all(match, query.language, query.language, query.limit));
    return rows.map(row => ({
      guid: String(row.rowid),
      title: row.title,
      bookTitle: row.title,
      author: row.author,
      language: query.language ?? row.languages.split(';')[0],
      infoUrl: `https://www.gutenberg.org/ebooks/${row.rowid}`,
      format: 'epub',
      sizeBytes: row.size,
      seeders: null,
      leechers: null,
      freeleech: true,
      primaryFileCount: 1,
    }));
  },

  async resolveFile(release, config, host) {
    const book = catalogue(db => db.prepare('SELECT title, path, size FROM books WHERE rowid = ?').get(release.guid));
    if (!book) throw host.fail('error', 'This edition is no longer listed on the Gutenberg mirror.');
    const title = Array.from(book.title.replace(/[/\\:*?"<>|]/g, '_')).slice(0, 55).join('');
    return {
      url: `${config.baseUrl.replace(/\/+$/, '')}/${book.path}`,
      fileName: `${title} - PG${release.guid}.epub`,
      sizeBytes: book.size,
      format: 'epub',
    };
  },
};
