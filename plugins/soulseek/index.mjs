import { request } from 'node:http';

// Never send an API key or a peer path to BookOrbit. The local worker owns
// the manifest behind each opaque release ID. Inspection must not enqueue it.
async function broker(path, data, signal) {
  const socketPath = process.env.BOOKORBIT_SOULSEEK_SOCKET;
  if (!socketPath) throw new Error('Enable the BookOrbit Soulseek worker first.');
  const { promise, resolve, reject } = Promise.withResolvers();
  const req = request({
    socketPath, path, agent: false, signal,
    method: data ? 'POST' : 'GET', headers: { 'Content-Type': 'application/json' },
  }, resolve);
  req.on('error', reject);
  req.end(data && JSON.stringify(data));
  const response = await promise;
  let body = '';
  response.setEncoding('utf8');
  for await (const chunk of response) {
    body += chunk;
    if (body.length > 1024 * 1024) throw new Error('Soulseek response exceeds the metadata limit.');
  }
  if (response.statusCode !== 200) throw new Error(response.statusCode === 404 || response.statusCode === 409
    ? 'Soulseek selection expired. Refresh the release search.' : `Soulseek worker unavailable (${response.statusCode}).`);
  return JSON.parse(body);
}

function release(row, medium) {
  // Only explicit language markers count. Never substitute the request's
  // language, title, author, ISBN or the peer count for missing metadata.
  const english = row.language === 'en' || /(?:\[(?:en|eng|english)\]|\((?:en|eng|english)\))/i.test(row.title);
  return {
    guid: row.guid, title: row.title, format: row.format, sizeBytes: row.sizeBytes,
    fileCount: row.fileCount, primaryFileCount: row.fileCount,
    seeders: null, leechers: null, freeleech: false,
    ...(english ? { language: 'en' } : {}),
    ...(row.bitrateKbps ? { audio: { bitrateKbps: row.bitrateKbps } } : {}),
    soulseekAutomatic: row.automatic === true && (medium === 'ebook' || row.bitrateKbps > 0),
  };
}

export default {
  apiVersion: 1,
  version: '1.0.0',
  type: 'soulseek',
  label: 'Soulseek (slskd)',
  requiresCredential: false,
  credentialKind: null,
  mediaKinds: ['ebook', 'audiobook'],
  usesCategories: false,
  seedsBack: false,
  defaultBaseUrl: 'https://github.com/slskd/slskd',
  baseUrlHint: 'Project link only. Searches use the private local worker and share title and author with Soulseek.',

  async test() {
    const { ok } = await broker('/health', null, AbortSignal.timeout(5000));
    return ok ? { success: true, indexerName: this.label } : { success: false, error: 'slskd is not connected.' };
  },

  async search(query, config, host, signal) {
    const terms = [query.title, query.author].filter(Boolean).join(' ').replace(/[^\p{L}\p{N}]+/gu, ' ').trim().slice(0, 250);
    if (terms.length < 3) return [];
    const { results } = await broker('/search', { query: terms, medium: query.mediaKind }, signal);
    return results.map(row => release(row, query.mediaKind))
      .sort((a, b) => Number(b.soulseekAutomatic && !!b.language) - Number(a.soulseekAutomatic && !!a.language))
      .slice(0, query.limit);
  },

  async resolveFile(candidate, config, host, signal) {
    if (!/^[a-f0-9]{64}$/.test(candidate.guid)) throw host.fail('error', 'Invalid Soulseek release ID.');
    const { files } = await broker(`/releases/${candidate.guid}`, null, signal);
    return {
      url: `urn:bookorbit:soulseek:${candidate.guid}`,
      fileName: files[0].name, format: candidate.format, sizeBytes: candidate.sizeBytes,
      managedFiles: files,
    };
  },
};
