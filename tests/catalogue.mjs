import { appendFile } from 'node:fs/promises';
import { join } from 'node:path';

const books = [
  { title: 'Optics', author: 'Eugene Hecht', year: 2017, format: 'PDF', seeders: undefined },
  { title: 'Principles of Optics', author: 'Max Born', seeders: 0, leechers: 2, checkedAt: '2026-01-01T00:00:00Z' },
  { title: 'Modern Optics', seeders: null, checkedAt: 'invalid', guid: 'not-a-release', url: 'https://example.org/book' },
];

export default {
  apiVersion: 1,
  type: 'reading-list',
  label: 'Reading list',
  mediaKinds: ['ebook'],
  requiresCredential: false,
  credentialKind: null,
  usesCategories: false,
  seedsBack: false,
  async test() {
    return { success: true, indexerName: this.label };
  },
  async searchCatalogue({ title, limit }, signal) {
    // Record actual calls so the test can distinguish an omitted search from discarded results.
    await appendFile(join(process.env.APP_DATA_PATH, 'catalogue-queries'), `${title}\n`, { signal });
    return books.filter(book => book.title.includes(title)).slice(0, limit)
      .map(book => ({ ...book, source: this.label }));
  },
};
