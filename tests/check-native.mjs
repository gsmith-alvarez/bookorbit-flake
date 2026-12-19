import assert from 'node:assert/strict';
import { mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import scoring from './dist/modules/book-request/indexers/release-scoring.js';
import worker from './dist/modules/book-request/fulfillment/soulseek-transfer.js';

const request = {
  mediaKind: 'ebook', title: 'Pride and Prejudice', authors: ['Jane Austen'], language: 'en',
  seriesName: null, seriesIndex: null, isbns: [], preferredFormats: ['epub'],
  tiers: [{ name: 'Reading', conditions: { languages: ['en'], formats: ['epub'], minSeeders: 1 } }],
};
const candidate = {
  title: 'Jane Austen - Pride and Prejudice [English].epub', language: 'en', format: 'epub',
  sizeBytes: 500000, seeders: null, leechers: null, soulseekAutomatic: true,
};
const ranked = scoring.scoreRelease(candidate, request, true);
assert.equal(ranked.manualOnly, false);
assert.ok(ranked.score >= 80);
const item = scoring.toReleaseItem(ranked, 'Soulseek', request);
assert.equal(item.tier, 0);
assert.equal(item.seeders, null);
assert.equal(item.freeleech, false);
assert.ok(scoring.scoreRelease(candidate, request).score < ranked.score);
for (const update of [{ language: undefined }, { soulseekAutomatic: false }, { sizeBytes: 100 },
    { title: 'Pride and Prejudice.epub' }, { title: 'Jane Austen - Pride and Prejudice 2.epub' }]) {
  assert.equal(scoring.scoreRelease({ ...candidate, ...update }, request, true).manualOnly, true);
}
const audio = { ...candidate, title: 'Jane Austen - Pride and Prejudice [English]', format: 'mp3', fileCount: 26, sizeBytes: 90_000_000 };
const listening = { ...request, mediaKind: 'audiobook', preferredFormats: ['mp3'] };
assert.ok(scoring.scoreRelease(audio, listening, true).manualOnly);
const tracks = scoring.scoreRelease({ ...audio, audio: { bitrateKbps: 128 } }, listening, true);
assert.ok(!tracks.manualOnly && !tracks.reasons.some(r => r.code === 'likelySeveralBooks'));

const { GUID, STAGING } = process.env;
const urn = `urn:bookorbit:soulseek:${GUID}`;
assert.equal(worker.managedGuid(urn), GUID);
for (const invalid of [`${urn}/other`, 'http://localhost/', `urn:other:${GUID}`]) {
  assert.equal(worker.managedGuid(invalid), undefined);
}
for (const name of ['../file', 'dir\\file', '.hidden', 'TRACK']) {
  assert.throws(() => worker.checkedManifest([{ name, size: 3 }, { name: 'track', size: 1 }], 4));
}
await mkdir(join(STAGING, '7'), { recursive: true });
await writeFile(join(STAGING, '7', '01 of 02.mp3'), 'interrupted');
const { contentPath, total } = await worker.transferSoulseek(7, GUID, STAGING, AbortSignal.timeout(5000), assert.fail);
assert.equal(total, 6);
assert.deepEqual((await readdir(contentPath)).sort(), ['01 of 02.mp3', '02 of 02.mp3']);
assert.equal(await readFile(join(contentPath, '01 of 02.mp3'), 'utf8'), 'one');
assert.equal(await readFile(join(contentPath, '02 of 02.mp3'), 'utf8'), 'two');
