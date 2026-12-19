/// <reference lib="es2024.promise" />
import { createHash } from 'node:crypto';
import { createWriteStream } from 'node:fs';
import { mkdir, rm } from 'node:fs/promises';
import { request, type IncomingMessage } from 'node:http';
import { join } from 'node:path';
import { pipeline } from 'node:stream/promises';
import { setTimeout as delay } from 'node:timers/promises';

const MANAGED = /^urn:bookorbit:soulseek:([a-f0-9]{64})$/;
export function managedGuid(value: string): string | undefined {
  return MANAGED.exec(value)?.[1];
}

type Entry = { name: string; size: number };
type Batch = { state: 'downloading' | 'ready'; received: number; total: number; files: Entry[] };

export function checkedManifest(files: Entry[], expected: number | null): Entry[] {
  if (!Array.isArray(files) || !files.length || files.length > 500) throw new Error('Invalid Soulseek file count');
  const names = new Set<string>();
  let total = 0;
  for (const { name, size } of files) {
    if (typeof name !== 'string' || !name || name.startsWith('.') || /[\\/\x00-\x1f]/.test(name) ||
        Buffer.byteLength(name) > 255 || names.has(name.toLowerCase()) || !Number.isSafeInteger(size) || size <= 0) {
      throw new Error('Unsafe or duplicate Soulseek file');
    }
    names.add(name.toLowerCase());
    total += size;
  }
  if (total !== expected || total > 16 * 1024 ** 3) throw new Error('Soulseek release size changed');
  return files;
}

class PeerError extends Error {}

async function open(method: string, path: string, signal: AbortSignal, guid?: string): Promise<IncomingMessage> {
  const socketPath = process.env.BOOKORBIT_SOULSEEK_SOCKET;
  if (!socketPath) throw new PeerError('Soulseek worker not configured');
  const { promise, resolve, reject } = Promise.withResolvers<IncomingMessage>();
  const req = request({ socketPath, method, path, agent: false, signal, headers: { 'Content-Type': 'application/json' } }, resolve);
  req.on('error', reject);
  req.setTimeout(45_000, () => req.destroy(new Error('Soulseek worker timed out')));
  req.end(guid ? JSON.stringify({ guid }) : undefined);
  const response = await promise;
  const code = response.statusCode!;
  if (code >= 200 && code < 300) return response;
  response.resume();
  if (code >= 500) throw new Error(`Soulseek service unavailable (${code})`);
  throw new PeerError(`Soulseek refused this transfer (${code}). Check the peer or refresh the release search.`);
}

async function poll(path: string, signal: AbortSignal, guid?: string): Promise<Batch> {
  // The job ID is durable on both sides. A lost POST response must not create
  // a second batch; keep the same ID across retries and process restarts.
  for (let failures = 0; ; failures++) {
    try {
      const response = await open(guid ? 'POST' : 'GET', path, signal, guid);
      let body = '';
      response.setEncoding('utf8');
      for await (const chunk of response) {
        body += chunk;
        if (body.length > 1024 * 1024) throw new PeerError('Oversized transfer manifest');
      }
      return JSON.parse(body) as Batch;
    } catch (error) {
      if (signal.aborted || error instanceof PeerError || failures >= 3) throw error;
      await delay(1000 * 2 ** failures, undefined, { signal });
    }
  }
}

export async function transferSoulseek(
  downloadId: number, guid: string, directory: string, signal: AbortSignal,
  progress: (received: number, total: number) => void,
): Promise<{ contentPath: string; total: number }> {
  const id = createHash('sha256').update(`${downloadId}:${guid}`).digest('hex');
  const path = `/jobs/${id}`;
  try {
    let batch = await poll(path, signal, guid);
    while (batch.state === 'downloading') {
      progress(batch.received, batch.total);
      await delay(3000, undefined, { signal });
      batch = await poll(path, signal);
    }
    if (batch.state !== 'ready' || batch.received !== batch.total) throw new PeerError('Incomplete Soulseek batch');
    // A crash during local staging can leave a partial copy. Restage only our
    // own attempt from the verified batch, never append to ambiguous bytes.
    const files = checkedManifest(batch.files, batch.total);
    const root = join(directory, String(downloadId));
    await rm(root, { recursive: true, force: true });
    await mkdir(root, { recursive: true });
    for (const [index, file] of files.entries()) {
      const source = await open('GET', `${path}/files/${index}`, signal);
      if (Number(source.headers['content-length']) !== file.size) {
        source.destroy();
        throw new PeerError('Unexpected Soulseek file length');
      }
      const target = createWriteStream(join(root, file.name), { flags: 'wx', mode: 0o600 });
      await pipeline(source, target, { signal });
      if (target.bytesWritten !== file.size) throw new PeerError('Incomplete Soulseek file');
    }
    return { contentPath: files.length === 1 ? join(root, files[0].name) : root, total: batch.total };
  } catch (error) {
    // Never remove completed files or cancel unrelated transfers. A failed
    // cancellation must be visible rather than reported as a clean stop.
    try {
      const response = await open('DELETE', path, AbortSignal.timeout(10_000));
      response.resume();
    } catch (cancelError) {
      console.warn(`Soulseek job ${id} could not be cancelled: ${String(cancelError)}`);
    }
    throw error;
  }
}
